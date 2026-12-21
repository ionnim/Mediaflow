import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Mediaflow

@MainActor
struct LibraryChannelTests {
    private func item(_ id: String, _ type: String = "Movie", _ fields: [String: Any] = [:]) throws -> JellyfinItem {
        let row: [String: Any] = ["Id": id, "Name": id, "Type": type, "RunTimeTicks": 35_500_000]
        let data = try JSONSerialization.data(withJSONObject: row.merging(fields) { _, rhs in rhs })
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }

    @Test func fractionalBoundariesRepeatAcrossRelaunchAndClockChanges() throws {
        let clips = try ["A", "B"].map { try #require(LibraryChannelVideo(item($0))) }
        let channel = LibraryChannel(id: "test", name: "test", order: .seriesOrder)
        let anchor = Date(timeIntervalSinceReferenceDate: 750_000_000.123456)
        let guide = LibraryChannelSchedule(videos: clips, channel: channel, anchor: anchor)
        let mid = anchor.addingTimeInterval(2)
        let slots = guide.programs(at: mid, count: 4)
        #expect(slots.map(\.item.id) == ["A", "B", "A", "B"])
        #expect(slots[0].start == anchor)
        #expect(slots[0].end == slots[1].start)
        #expect(guide.programs(at: slots[0].end, count: 1).first?.item.id == "B")
        #expect(guide.programs(at: anchor.addingTimeInterval(-1), count: 1).first?.end == anchor)
        #expect(guide.programs(at: slots[1].end, count: 1).first?.item.id == "A")

        let rebuilt = LibraryChannelSchedule(videos: clips.reversed(), channel: channel, anchor: anchor)
        let tz1 = try #require(ISO8601DateFormatter().date(from: "2026-03-08T03:00:00-04:00"))
        let tz2 = try #require(ISO8601DateFormatter().date(from: "2026-03-08T07:00:00Z"))
        #expect(guide.programs(at: tz1, count: 4).map(\.start) == rebuilt.programs(at: tz2, count: 4).map(\.start))
    }

    @Test func titlePickerUsesRussianGenresAndExpandsOnlyPlayableEpisodes() throws {
        var catalog = LibraryChannelCatalog()
        let show = try item("show", "Series", ["Name": "Ёлки", "Genres": ["Comedy"]])
        let unused = try item("unused", "Series")
        let film = try item("film", "Movie", ["Name": "А зори здесь тихие", "Genres": ["Комедия", "Drama"],
                                                "CommunityRating": 8.5, "ProductionYear": 1972,
                                                "Studios": [["Name": "Netflix"]],
                                                "People": [["Id": "director", "Name": "Режиссёр", "Type": "Director"]]])
        let second = try item("e2", "Episode", ["SeriesId": show.id, "ParentIndexNumber": 1, "IndexNumber": 2])
        let first = try item("e1", "Episode", ["SeriesId": show.id, "ParentIndexNumber": 1, "IndexNumber": 1])
        let missing = try item("virtual", "Episode", ["SeriesId": show.id, "LocationType": "Virtual"])
        catalog.insert([show, unused, film, second, first, missing],
                       from: .init(id: "library", name: "Media", collectionType: "mixed", imageTags: nil))
        catalog.finish()

        #expect(catalog.pickerTitles.map(\.id) == [film.id, show.id])
        #expect(catalog.options.map(\.name) == ["Фильмы", "Телешоу", "Драма", "Комедия"])
        let comedy = try #require(catalog.options.first { $0.name == "Комедия" })
        #expect(Set(catalog.matches(comedy.source).map(\.item.id)) == [film.id, first.id, second.id])
        #expect(catalog.matches(.titles([show.id, film.id])).map(\.item.id) == [first.id, film.id, second.id])

        let facets = PersonalChannelFacets(items: catalog.pickerTitles, ideas: Set(PersonalChannelIdea.allCases))
        #expect(facets.options[.genres]?.map(\.title) == ["Драма", "Комедия"])
        #expect(facets.options[.services]?.map(\.title) == ["Netflix"])
        #expect(facets.options[.people]?.map(\.title) == ["Режиссёр"])
        #expect(facets.matching(catalog.pickerTitles, ideas: [.people, .shows],
                                refinements: .init(choices: [.people: ["director"]])).map(\.id) == [film.id])
        #expect(facets.matching(catalog.pickerTitles, ideas: [.ratings], refinements: .init()).map(\.id) == [film.id])
    }

    @Test func channelRefinementsCombineServicesDecadesAndRatingAndKeepFavoritesFirst() throws {
        let older = try item("older", "Movie", ["ProductionYear": 1999, "CommunityRating": 8.7, "Tags": ["Netflix"]])
        let good = try item("good", "Movie", ["ProductionYear": 2014, "CommunityRating": 7.6, "Tags": ["Netflix"]])
        let better = try item("better", "Movie", ["ProductionYear": 2020, "CommunityRating": 8.6,
                                                   "Studios": [["Name": "Netflix"], ["Name": "Amazon Studios"]]])
        let show = try item("show", "Series", ["ProductionYear": 2012, "CommunityRating": 8.8, "Tags": ["Prime Video"]])
        let unrelated = try item("unrelated", "Movie", ["ProductionYear": 2012, "CommunityRating": 8.8, "Tags": ["Okko"]])
        let titles = [older, good, better, show, unrelated]
        let facets = PersonalChannelFacets(items: titles, ideas: Set(PersonalChannelIdea.allCases), favorites: [better.id])
        #expect(facets.options[.years]?.map(\.title) == ["2020-е", "2010-е", "1990-е"])
        #expect(facets.options[.movies]?.first?.id == better.id)
        let ideas: Set<PersonalChannelIdea> = [.services, .years, .ratings]
        var choices = PersonalChannelRefinements(choices: [.services: ["Netflix", "Prime Video"], .years: ["2010", "2020"]])
        #expect(facets.matching(titles, ideas: ideas, refinements: choices).map(\.id) == [better.id, show.id])
        choices.minimumRating = 7
        #expect(facets.matching(titles, ideas: ideas, refinements: choices).map(\.id) == [good.id, better.id, show.id])
        #expect(facets.matching(titles, ideas: [.movies, .shows],
                                refinements: .init(choices: [.movies: [older.id], .shows: [show.id]])).map(\.id) == [older.id, show.id])
    }

    @Test func channelRefinementsUseStudioCoverageAndProminentPeople() throws {
        let movies = try (1...10).map { index in
            try item("movie\(index)", "Movie", [
                "Studios": [["Name": index <= 5 ? "Universal Pictures" : "Universal"]]
                    + (index < 10 ? [["Name": "Only nine films"]] : []),
                "People": [["Id": "lead", "Name": "Главная роль", "Type": "Actor"]]
            ])
        }
        let show = try item("show", "Series", ["Studios": [["Name": "Independent TV", "Id": "indie"]],
                                               "People": [["Id": "guest", "Name": "Гость", "Type": "Actor"]]])
        let facets = PersonalChannelFacets(items: movies + [show], ideas: [.studios, .people])
        #expect(facets.options[.studios]?.map(\.title) == ["Universal", "Independent TV"])
        #expect(facets.options[.people]?.first?.id == "lead")
        #expect(facets.matching(movies + [show], ideas: [.studios],
                                refinements: .init(choices: [.studios: ["universal"]])).count == 10)
    }

    @Test func channelBubblesStartAtDifferentScatteredLayouts() {
        for size in [CGSize(width: 402, height: 630), CGSize(width: 560, height: 465), CGSize(width: 1500, height: 710)] {
            let count = PersonalChannelIdea.allCases.count
            var previous: [CGPoint] = []
            for seed in UInt64(1)...5 {
                let layout = PersonalChannelBubbleLayout(size: size, count: count, seed: seed)
                let centers = layout.centers
                let radius = layout.diameter * 0.52
                #expect(layout.diameter > 100)
                #expect(centers.count == count && centers != previous)
                #expect(centers == PersonalChannelBubbleLayout(size: size, count: count, seed: seed).centers)
                let inside = centers.allSatisfy {
                    (radius ... (size.width - radius)).contains($0.x) && (radius ... (size.height - radius)).contains($0.y)
                }
                let separated = centers.indices.allSatisfy { index in
                    centers.dropFirst(index + 1).allSatisfy { other in
                        hypot(centers[index].x - other.x, centers[index].y - other.y) > layout.diameter * 1.035
                    }
                }
                #expect(inside && separated)
                previous = centers
            }
        }
    }

    @Test func channelBubblesDriftWithinTheirAreaAndPushAtContact() {
        let size = CGSize(width: 402, height: 630)
        let layout = PersonalChannelBubbleLayout(size: size, count: PersonalChannelIdea.allCases.count, seed: 1)
        #expect(layout.centers(at: 0) == layout.centers)
        #expect(layout.centers(at: 3) != layout.centers)
        let radius = layout.diameter / 2
        for seconds in stride(from: 0.25, through: 24.0, by: 0.25) {
            let moved = layout.centers(at: seconds)
            for (index, point) in moved.enumerated() {
                #expect(hypot(point.x - layout.centers[index].x, point.y - layout.centers[index].y) < 18)
                #expect((radius...(size.width - radius)).contains(point.x))
                #expect((radius...(size.height - radius)).contains(point.y))
                for other in moved.dropFirst(index + 1) {
                    #expect(hypot(point.x - other.x, point.y - other.y) >= layout.diameter - 0.01)
                }
            }
        }

        let approaching = [CGPoint(x: 56, y: 80), CGPoint(x: 132, y: 80)]
        let touching = PersonalChannelBubbleLayout.resolvingContacts(approaching, diameter: 80, in: size)
        #expect((80...83).contains(touching[1].x - touching[0].x))
        #expect(abs((touching[0].x + touching[1].x) / 2 - 94) < 0.001)
        #expect(touching.allSatisfy { $0.y == 80 })

        func firstX(separation: CGFloat) -> CGFloat {
            let pair = [CGPoint(x: 56, y: 80), CGPoint(x: 56 + separation, y: 80)]
            return PersonalChannelBubbleLayout.resolvingContacts(pair, diameter: 80, in: size)[0].x
        }
        let justBefore = firstX(separation: 80.01)
        let atContact = firstX(separation: 80)
        let justAfter = firstX(separation: 79.99)
        #expect(abs((atContact - justBefore) - (justAfter - atContact)) < 0.0001)
    }

    @Test func bubbleTrajectoryMatchesTheDriftAndLoopsContinuously() throws {
        let size = CGSize(width: 402, height: 630)
        let layout = PersonalChannelBubbleLayout(size: size, count: PersonalChannelIdea.allCases.count, seed: 1)
        let trajectory = try #require(PersonalChannelBubbleTrajectory(layout))
        let opening = Double(PersonalChannelBubbleTrajectory.openingFrames)
        let end = Double(PersonalChannelBubbleTrajectory.lastFrame)
        let openingDuration = PersonalChannelBubbleLayout.driftStartDuration
        let period = PersonalChannelBubbleLayout.driftPeriod

        for path in trajectory.offsets {
            let first = PersonalChannelBubbleTrajectory.offset(on: path, at: opening)
            let last = PersonalChannelBubbleTrajectory.offset(on: path, at: end)
            #expect(hypot(last.x - first.x, last.y - first.y) < 0.0001)
            let before = PersonalChannelBubbleTrajectory.offset(on: path, at: end - 0.05)
            let after = PersonalChannelBubbleTrajectory.offset(on: path, at: opening + 0.05)
            #expect(hypot(2 * first.x - before.x - after.x, 2 * first.y - before.y - after.y) < 0.02)
        }

        for time in stride(from: 0.0, through: 45, by: 0.125) {
            let frame = time <= openingDuration
                ? time / openingDuration * opening
                : opening + (time - openingDuration) / period * (end - opening)
            let reference = layout.centers(at: time)
            let rendered = trajectory.offsets.enumerated().map { index, path in
                let offset = PersonalChannelBubbleTrajectory.offset(on: path, at: frame)
                return CGPoint(x: layout.centers[index].x + offset.x, y: layout.centers[index].y + offset.y)
            }
            for (index, point) in rendered.enumerated() {
                #expect(hypot(point.x - reference[index].x, point.y - reference[index].y) < 0.15)
                #expect(rendered.dropFirst(index + 1).allSatisfy {
                    hypot(point.x - $0.x, point.y - $0.y) >= layout.diameter
                })
            }
        }
    }

    @Test func liveTVGroupsMergeAliasesAndKeepUnclassifiedChannelsLast() throws {
        let channel = try JSONDecoder().decode(JellyfinChannel.self, from: Data("""
            {"Id":"provider","Name":"Sports HD","Genres":["Sports"]}
            """.utf8))
        #expect(LiveTVChannelGenre.declared(on: channel) == "Спорт")
        #expect(LiveTVChannelGenre.russianNames(["Movies", "кино", "Food &amp; Cooking"]) == ["Кино", "Кулинария"])
        #expect(LiveTVChannelGenre.mostCommon(in: [["Comedy", "Комедия", "Comedies"], ["Sport"], ["Sports"]]) == "Спорт")
        let local = LibraryChannel(name: "Моя комедия", source: .genres(["Comedy"]))
        let store = LibraryChannelStore(profile: .init(serverID: "genre-test", userID: "genre-test"))
        #expect(store.genre(for: local) == "Комедия")
        let grouped = LiveTVChannelGroup.group(["unknown", "football", "first", "second"]) { name in
            switch name {
            case "football": "Спорт"
            case "first": "Комедия"
            case "second": "комедия"
            default: LiveTVChannelGenre.unspecified
            }
        }
        #expect(grouped.map(\.title) == ["Комедия", "Спорт", "Без жанра"])
        #expect(grouped.first?.channels == ["first", "second"])
    }

    @Test func lookupCanApplyAnIdeaThatWasNotChosenOnTheFirstPage() throws {
        let film = try item("one", "Movie", ["Name": "Фильм", "OriginalTitle": "Original Film", "Tags": ["Okko"]])
        let show = try item("two", "Series", ["Name": "Сериал"])
        let facets = PersonalChannelFacets(items: [film, show], ideas: [.movies, .shows, .services])
        #expect(facets.options[.movies]?.first?.matches("original") == true)
        #expect(facets.options[.services]?.first?.matches("окко") == true)
        let initial: Set<PersonalChannelIdea> = [.genres]
        var choices = PersonalChannelRefinements()
        choices.toggleSearchResult(film.id, for: .movies, startingWith: initial)
        #expect(choices.activeIdeas(startingWith: initial) == [.genres, .movies])
        #expect(facets.matching([film, show], ideas: choices.activeIdeas(startingWith: initial), refinements: choices).map(\.id) == [film.id])
        choices.toggleSearchResult(film.id, for: .movies, startingWith: initial)
        #expect(choices.activeIdeas(startingWith: initial) == initial)
    }

    @Test func copyingADayKeepsItsScheduleAndReplacesTheDestinationWithNewSlots() {
        let morning = LibraryChannelWeek.Slot(day: .monday, start: 420, end: 540, titleIDs: ["morning"])
        let evening = LibraryChannelWeek.Slot(day: .monday, start: 900, end: 960, titleIDs: ["evening", "film"])
        let saturday = LibraryChannelWeek.Slot(day: .saturday, start: 900, end: 960, titleIDs: ["old"])
        var week = LibraryChannelWeek(slots: [morning, evening, saturday])
        week.copySchedule(from: .monday, to: .saturday)
        #expect(week.slots(on: .monday) == [morning, evening])
        let copied = week.slots(on: .saturday)
        #expect(copied.map(\.timeRange) == [morning.timeRange, evening.timeRange])
        #expect(copied.map(\.titleIDs) == [morning.titleIDs, evening.titleIDs])
        #expect(Set(week.slots.map(\.id)).count == 4 && !copied.contains { $0.id == saturday.id })
        let unchanged = week
        week.copySchedule(from: .monday, to: .monday)
        week.copySchedule(from: .wednesday, to: .saturday)
        #expect(week == unchanged)
    }

    @Test func channelLogoDefaultsToMediaflowForLocalChannelsAndKeepsThePersistedColor() throws {
        let legacy = Data(#"{"id":"7FAF3DD3-2751-45B9-984C-1DDCF3C79ADD","name":"Мой эфир","source":{"all":{}},"order":"shuffled","symbol":"tv","isHidden":false,"isExample":false}"#.utf8)
        var channel = try JSONDecoder().decode(LibraryChannel.self, from: legacy)
        #expect(channel.mediaflowLogoColor == .white)
        #expect(LibraryChannel.favorites.mediaflowLogoColor == nil)
        #expect(LibraryChannelCatalog.ownerChannels.allSatisfy { $0.mediaflowLogoColor == nil })
        channel.logoColor = .cyan
        let saved = try JSONEncoder().encode(channel)
        #expect(try JSONDecoder().decode(LibraryChannel.self, from: saved).mediaflowLogoColor == .cyan)
    }

    @Test func weeklyAssignmentsRunToTheEndAndUseWholeProgrammes() throws {
        let morning = try #require(ISO8601DateFormatter().date(from: "2026-12-07T07:00:00+03:00"))
        let morningShow = "show"
        let episodes = try (1...2).map { index in
            try #require(LibraryChannelVideo(item("e\(index)", "Episode", ["SeriesId": morningShow,
                "ParentIndexNumber": 1, "IndexNumber": index, "RunTimeTicks": 39_000_000_000])))
        }
        let film = try #require(LibraryChannelVideo(item("film", "Movie", ["RunTimeTicks": 42_000_000_000])))
        let morningSlot = LibraryChannelWeek.Slot(day: .monday, start: 420, end: 540, titleIDs: [morningShow])
        let week = LibraryChannelWeek(slots: [
            .init(day: .monday, start: 0, end: 420, titleIDs: [film.item.id]), morningSlot,
            .init(day: .monday, start: 540, end: 780, titleIDs: [film.item.id]),
        ], timeZoneID: "Europe/Moscow", createdAt: morning)
        #expect(!week.accepts(.init(day: .monday, start: 510, end: 600, titleIDs: [film.item.id])))
        #expect(week.accepts(morningSlot))

        let channel = LibraryChannel(name: "Week", order: .guideOrder, week: week)
        let schedule = LibraryChannelSchedule(videos: episodes + [film], channel: channel)
        let plan = schedule.programs(at: morning, count: 3)
        #expect(plan.map(\.item.id) == ["e1", "e2", film.item.id])
        #expect(plan.map(\.start) == [morning, morning.addingTimeInterval(65 * 60), morning.addingTimeInterval(130 * 60)])
        #expect(plan[1].end == plan[2].start)
        let restored = LibraryChannelSchedule(orderedVideos: episodes + [film], anchor: channel.anchor, week: channel.week)
        #expect(restored.programs(at: morning.addingTimeInterval(70 * 60), count: 2).map(\.start) == plan.dropFirst().map(\.start))
    }

    @Test func weeklyFilmChoicesRotateByDayAndWeeklyBoundaryKeepsVideosWhole() throws {
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-12-07T00:00:00Z"))
        let movies = try ["filmA", "filmB"].map { id in
            try #require(LibraryChannelVideo(item(id, "Movie", ["RunTimeTicks": 54_000_000_000])))
        }
        let ids = movies.map(\.item.id)
        let week = LibraryChannelWeek(slots: [.init(day: .monday, start: 0, end: 90, titleIDs: ids),
                                               .init(day: .tuesday, start: 0, end: 90, titleIDs: ids)],
                                      timeZoneID: "UTC", createdAt: midnight)
        let schedule = LibraryChannelSchedule(orderedVideos: movies, anchor: nil, week: week)
        let monday = try #require(schedule.currentProgram(at: midnight))
        let tuesday = try #require(schedule.currentProgram(at: midnight.addingTimeInterval(86_400)))
        #expect(monday.item.id != tuesday.item.id)

        let clip = try #require(LibraryChannelVideo(item("clip", "Movie", ["RunTimeTicks": 39_000_000_000])))
        let weekly = LibraryChannelSchedule(orderedVideos: [clip], anchor: nil,
                                           week: .init(timeZoneID: "UTC", createdAt: midnight))
        let nextMonday = midnight.addingTimeInterval(7 * 86_400)
        let gap = nextMonday.addingTimeInterval(-2 * 60)
        #expect(weekly.currentProgram(at: gap) == nil)
        #expect(weekly.programs(at: gap, count: 1).first?.start == nextMonday)
    }

    @Test func episodeTitleDisambiguatesTheSameSeasonAndNumberAcrossRemakes() throws {
        func episode(_ id: String, seriesID: String, title: String, originalTitle: String) throws -> JellyfinItem {
            try item(id, "Episode", ["SeriesName": "Show", "SeriesId": seriesID, "ParentIndexNumber": 2,
                                     "IndexNumber": 5, "Name": title, "OriginalTitle": originalTitle])
        }
        func broadcast(_ title: String?) -> JellyfinProgram {
            .init(id: "listing", channelId: "20", channelName: nil, name: "Show", overview: nil,
                  startDate: nil, endDate: nil, genres: nil, imageTags: nil, isLive: nil, isNews: nil,
                  isMovie: nil, isSeries: true, isKids: nil, isSports: nil, seriesName: nil,
                  parentIndexNumber: 2, indexNumber: 5, episodeTitle: title, timerId: nil, seriesTimerId: nil)
        }
        let earlier = try episode("earlier-e5", seriesID: "original", title: "Прилив", originalTitle: "High Tide")
        let later = try episode("later-e5", seriesID: "remake", title: "Отлив", originalTitle: "Low Tide")
        let distinct = OwnerChannelImport.LibraryIndex(items: [earlier, later])
        #expect(distinct.match(broadcast("Отлив"))?.id == later.id)
        #expect(distinct.match(broadcast("  high TIDE "))?.id == earlier.id)
        #expect(distinct.match(broadcast(nil)) == nil)
        #expect(distinct.match(broadcast("Episode 5")) == nil)

        let sameTitle = try episode("other-e5", seriesID: "another-remake", title: "Прилив", originalTitle: "High Tide")
        let ambiguous = OwnerChannelImport.LibraryIndex(items: [earlier, sameTitle])
        #expect(ambiguous.match(broadcast("Прилив")) == nil)
    }

    @Test func proposalsAndFavoritesUseOnlyPlayableItemsAndInheritSeriesMetadata() throws {
        let series = try item("s", "Series", ["Genres": ["Animation"], "UserData": ["IsFavorite": true]])
        let episode = try item("ep", "Episode", ["SeriesId": "s", "SeriesName": "Show"])
        let unavailable = try item("missing", "Episode", ["SeriesId": "s", "LocationType": "Virtual"])
        let zero = try item("no-duration", "Movie", ["RunTimeTicks": 0])
        let favorite = try item("fav", "Movie", ["UserData": ["IsFavorite": true]])
        let video = try item("clip", "Video")
        let folder = JellyfinLibrary(id: "v", name: "Video", collectionType: "mixed", imageTags: nil)
        var catalog = LibraryChannelCatalog()
        catalog.insert([series, episode, unavailable, zero, favorite, video], from: folder)
        catalog.finish()
        #expect(Set(catalog.matches(.favorites).map(\.item.id)) == ["fav", "ep"])
        #expect(catalog.matches(.genres(["Animation"])).map(\.item.id) == ["ep"])
        #expect(catalog.matches(.lineup(["clip", "missing", "fav", "clip"])).map(\.item.id) == ["clip", "fav", "clip"])
        #expect(LibraryChannelCatalog.retiredPresetIDs.isDisjoint(with: catalog.themes.map(\.id)))
        #expect(catalog.usesUnratedExamples)
        let channel = LibraryChannel(id: "x", name: "x")
        let shuffled = LibraryChannelSchedule(videos: catalog.matches(.all), channel: channel)
        let reordered = LibraryChannelSchedule(videos: catalog.matches(.all).reversed(), channel: channel)
        let now = Date()
        #expect(shuffled.programs(at: now, count: 8).map(\.item.id) == reordered.programs(at: now, count: 8).map(\.item.id))
        #expect(LibraryChannelSchedule(videos: [], channel: channel).programs(at: now, count: 1).isEmpty)
    }

    @Test func stockMoviesRespectRatingAndTwoChannelCap() throws {
        let films = try (1...35).map {
            try item("m\($0)", "Movie", ["Genres": ["Animation", "Family", "Science Fiction"],
                                         "CommunityRating": $0 == 1 ? 6.0 : 7.5])
        }
        var catalog = LibraryChannelCatalog()
        catalog.insert(films, from: .init(id: "m", name: "Movies", collectionType: "movies", imageTags: nil))
        catalog.finish()
        let reserved = LibraryChannel(name: "Базовый канал", source: .lineup(["m2", "m2"]), sourceChannelID: "original")
        let manual = LibraryChannel(name: "Ручной выбор", source: .lineup(["m2", "m3"]))
        let selections = catalog.stockMovieLists(channels: catalog.themes + [reserved, manual])
        var count = ["m2": 1]
        for list in selections.values {
            #expect(list.count <= 24)
            #expect(!list.contains("m1"))
            for id in Set(list) { count[id, default: 0] += 1 }
        }
        #expect(count.values.allSatisfy { $0 <= 2 })
        #expect(catalog.themes.map(\.name) == ["Фантастика"])
        #expect(selections[LibraryChannelCatalog.fantasyID]?.count == 24)
        #expect(!catalog.usesUnratedExamples)
    }

    @Test func alternateMovieFilesShareTheTwoChannelLimit() throws {
        let metadata: [String: Any] = ["Name": "Fixture Feature", "ProductionYear": 2015, "CommunityRating": 8,
                                       "Genres": ["Action", "Adventure", "Comedy"], "Tags": ["based on true story"]]
        let hd = try item("spy-hd", "Movie", metadata.merging(["ProviderIds": ["Tmdb": "123"]]) { _, rhs in rhs })
        let uhd = try item("spy-uhd", "Movie", metadata.merging([
            "Name": "Fixture Feature 4K", "ProviderIds": ["Tmdb": "123"]
        ]) { _, rhs in rhs })
        let metadataLight = try item("spy-backup", "Movie", metadata)
        let remake = try item("spy-remake", "Movie", metadata.merging(["ProductionYear": 2025]) { _, rhs in rhs })
        var catalog = LibraryChannelCatalog()
        catalog.insert([hd, uhd, metadataLight, remake],
                       from: .init(id: "m", name: "Movies", collectionType: "movies", imageTags: nil))
        catalog.finish()
        let legacy = LibraryChannel(id: "guide.original", name: "Комедии", source: .lineup([hd.id]),
                                    sourceChannelID: "original", sourceNumber: "15")
        let bases = LibraryChannelCatalog.baseChannels.filter { $0.sourceNumber != legacy.sourceNumber }
        let selections = catalog.stockMovieLists(channels: bases + catalog.themes + [legacy])
        let equivalentIDs = Set([hd.id, uhd.id, metadataLight.id])
        #expect(selections.values.filter { !$0.filter(equivalentIDs.contains).isEmpty }.count == 1)
        #expect(selections.values.allSatisfy { $0.filter(equivalentIDs.contains).count < 2 })
        #expect(selections.values.contains { $0.contains(remake.id) })
    }

    @Test func thematicChannelsUseReleaseYearsAndExplicitAdaptationTags() throws {
        let prior = try item("prior", "Movie", ["ProductionYear": 1969, "Tags": ["cult film"], "CommunityRating": 8])
        let first = try item("first", "Movie", ["ProductionYear": 1970, "Tags": ["Cult Classic"], "CommunityRating": 8])
        let second = try item("second", "Fixture Cult Film", ["ProductionYear": 1985,
                                                  "CommunityRating": 8, "Tags": ["cult classic"]])
        let last = try item("last", "Movie", ["ProductionYear": 2009, "Tags": ["cult movie"], "CommunityRating": 7])
        let later = try item("later", "Movie", ["ProductionYear": 2010, "Tags": ["cult film"], "CommunityRating": 8])
        let ordinary = try item("ordinary", "Movie", ["ProductionYear": 1990, "Tags": ["nostalgic"], "CommunityRating": 9])
        let trueStory = try item("true", "Movie", ["Tags": [" Based on True Story "], "CommunityRating": 7])
        let russianStory = try item("russian", "Movie", ["Tags": ["Основано на реальных событиях"], "CommunityRating": 7])
        let book = try item("comic", "Movie", ["Tags": ["based on graphic novel"], "CommunityRating": 7])
        let superhero = try item("superhero", "Movie", ["Tags": ["superhero", "comic book shop"], "CommunityRating": 9])
        let low = try item("low", "Movie", ["ProductionYear": 1991, "Tags": ["based on comic", "cult film"],
                                           "CommunityRating": 6])
        let crossover = try item("crossover", "Movie", ["ProductionYear": 1999,
            "Tags": ["cult film", "based on comic", "based on true story"], "CommunityRating": 8])
        var catalog = LibraryChannelCatalog()
        catalog.insert([prior, first, second, last, later, ordinary, trueStory, russianStory, book, superhero, low, crossover],
                       from: .init(id: "m", name: "Movies", collectionType: "movies", imageTags: nil))
        catalog.finish()

        let selections = catalog.automaticLineups(channels: LibraryChannelCatalog.baseChannels + catalog.themes)
        let nostalgia = Set(selections["builtin.201"] ?? [])
        let stories = Set(selections["builtin.202"] ?? [])
        let comics = Set(selections["builtin.203"] ?? [])
        #expect(nostalgia.subtracting([crossover.id]) == [first.id, second.id, last.id])
        #expect(stories.subtracting([crossover.id]) == [trueStory.id, russianStory.id])
        #expect(comics.subtracting([crossover.id]) == [book.id])
        #expect(selections.values.filter { $0.contains(crossover.id) }.count == 2)
    }

    @Test func savedProfilesRetireTwoBuiltInChannelsAndRenameFantasy() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let store = LibraryChannelStore(profile: profile, defaults: defaults)
        let fantasy = LibraryChannel(id: LibraryChannelCatalog.fantasyID, name: "Фантастика и приключения",
                                     symbol: "sparkles", source: .genres(["Science Fiction"]), isHidden: true, isExample: true)
        let personal = LibraryChannel(name: "Кино на вечер", source: .movies)
        for id in ["example.movies", "example.family"] {
            store.save(.init(id: id, name: id, source: .movies, isExample: true))
        }
        store.save(fantasy)
        store.save(personal)

        let reopened = LibraryChannelStore(profile: profile, defaults: defaults)
        let library = Library()
        library.items["viewer"] = try [
            item("space", "Movie", ["Genres": ["Science Fiction", "Family"], "CommunityRating": 8])
        ]
        await reopened.reload(using: library)
        var renamed = fantasy
        renamed.name = "Фантастика"
        #expect(reopened.channels.first { $0.id == fantasy.id } == renamed)
        #expect(reopened.channels.contains(personal))
        #expect(LibraryChannelCatalog.retiredPresetIDs.isDisjoint(with: reopened.channels.map(\.id)))
    }

    @Test func existingNumberedChannelsKeepEditsAndAnOriginallyEmptyLineupCanRecover() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = Library()
        let existing = try item("owned", "Movie", ["Genres": ["Comedy"], "CommunityRating": 6])
        let alternate = try item("fallback", "Movie", ["Genres": ["Action"], "CommunityRating": 7])
        library.items["me"] = [existing, alternate]
        let store = LibraryChannelStore(profile: .init(serverID: "server", userID: "me"), defaults: defaults)
        let saved = LibraryChannel(id: "guide.original", name: "Моя комедия", logoData: Data([1]),
                                   source: .lineup([existing.id]), order: .guideOrder, isHidden: true,
                                   sourceChannelID: "original", sourceImageTag: "logo", sourceNumber: "15",
                                   suggestedItemIDs: [])
        let empty = LibraryChannel(id: "guide.empty", name: "Боевики", source: .lineup([]), order: .guideOrder,
                                   sourceChannelID: "empty", sourceNumber: "33", suggestedItemIDs: [])
        store.addPresets([saved, empty])
        await store.reload(using: library)
        #expect(store.channels.filter { $0.sourceNumber == "15" } == [saved])
        #expect(store.schedule(for: saved).programs(at: .now, count: 1).first?.item.id == existing.id)
        library.items["me"] = [alternate]
        await store.reload(using: library, force: true)
        #expect(store.channels.filter { $0.sourceNumber == "15" } == [saved])
        #expect(store.schedule(for: saved).itemCount == 0)
        #expect(store.channels.filter { $0.sourceNumber == "33" } == [empty])
        #expect(store.isAvailable(empty))
        #expect(store.automaticItemIDs(for: empty) == [alternate.id])
    }

    @Test func sharedETVPreservesServerBoundariesAndPrivateChoicesAcrossProfiles() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = Library()
        let first = try item("first", "Movie", ["CommunityRating": 9, "Genres": ["Comedy"], "Tags": ["based on true story"]])
        let second = try item("second", "Movie", ["CommunityRating": 7])
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let boundary = Date(timeIntervalSince1970: Double(now + 60000) / 1000)
        func guide(_ user: String, allowed: Bool) -> ETVGuide {
            .init(serverId: "server", viewerId: user, serverTimeMs: now, ready: true, channels: [
                .init(number: "201", programs: [
                    .init(startMs: now - 90000, endMs: now + 60000, itemId: allowed ? first.id : nil),
                    .init(startMs: now + 60000, endMs: now + 120000, itemId: second.id),
                    .init(startMs: now + 120000, endMs: now + 180000, itemId: "removed")
                ])
            ])
        }
        let a = LibraryChannelStore(profile: .init(serverID: "server", userID: "a"), defaults: defaults)
        let b = LibraryChannelStore(profile: .init(serverID: "server", userID: "b"), defaults: defaults)
        let custom = LibraryChannel(name: "Мой", source: .titles([second.id]))
        let imported = LibraryChannel(id: "guide.old", name: "Тестовый канал", source: .automatic("201"),
                                      order: .guideOrder, sourceChannelID: "old", sourceNumber: "201")
        b.save(custom)
        b.addPresets([imported])
        library.items = ["a": [first, second], "b": [second, first]]
        library.guides = ["a": guide("a", allowed: true), "b": guide("b", allowed: false)]
        await a.reload(using: library)
        await b.reload(using: library)
        let shared = try #require(a.visibleChannels.first { $0.sourceNumber == "201" })
        #expect(!a.visibleChannels.contains { $0.sourceNumber == "202" })
        #expect(b.visibleChannels.filter { $0.sourceNumber == "201" } == [imported])
        let one = a.schedule(for: shared), two = b.schedule(for: imported)
        let firstSlot = try #require(one.currentProgram(at: .now))
        let blocked = try #require(two.currentProgram(at: .now))
        #expect(firstSlot.item.id == first.id)
        #expect(firstSlot.start == blocked.start && firstSlot.end == boundary && blocked.end == boundary)
        #expect(blocked.isUnavailable && blocked.title == "Передача недоступна")
        #expect(blocked.guideProgram(channel: imported, serverID: "server").libraryItemID == nil)
        #expect(two.cycleItems.map(\.id) == [second.id])
        #expect(one.currentProgram(at: boundary)?.item.id == second.id)
        #expect(two.currentProgram(at: boundary)?.item.id == second.id)
        #expect(two.currentProgram(at: boundary.addingTimeInterval(60))?.isUnavailable == true)
        #expect(two.currentProgram(at: boundary.addingTimeInterval(120)) == nil)
        #expect(!b.schedule(for: custom).isShared && !b.schedule(for: .favorites).isShared)
        #expect(b.schedule(for: custom).currentProgram(at: .now)?.item.id == second.id)
        let playback = LibraryChannelPlaybackContext(channel: imported, schedule: two, logoURL: nil, store: b)
        library.guides["b"] = guide("b", allowed: true)
        await b.reload(using: library)
        #expect(playback.currentSchedule.currentProgram(at: .now)?.item.id == first.id)
        library.guides["b"] = .init(serverId: "server", viewerId: "b", serverTimeMs: now, ready: false, channels: [])
        await b.reload(using: library)
        #expect(b.waitingForETV && b.isAvailable(imported))
        #expect(b.schedule(for: imported).currentProgram(at: .now)?.item.id == first.id)
        library.guides.removeAll()
        await a.reload(using: library)
        #expect(!a.hasSharedETV && !a.schedule(for: shared).isShared)
        #expect(a.visibleChannels.contains { $0.sourceNumber == "202" })
    }

    @Test func etvRejectsOtherProfilesAndGapsAndUsesTheServerClock() throws {
        let profile = ProfileKey(serverID: "server", userID: "user")
        let start: Int64 = 1_800_000_000_000
        func response(_ next: Int64) -> ETVGuide {
            .init(serverId: "server", viewerId: "user", serverTimeMs: start, ready: true, channels: [
                .init(number: "201", programs: [.init(startMs: start, endMs: start + 60000, itemId: nil),
                                                .init(startMs: next, endMs: start + 120000, itemId: nil)])])
        }
        let valid = response(start + 60000)
        try valid.validate(for: profile)
        #expect(throws: APIError.self) { try valid.validate(for: .init(serverID: "server", userID: "other")) }
        #expect(throws: APIError.self) { try valid.validate(for: .init(serverID: "other", userID: "user")) }
        #expect(throws: APIError.self) { try response(start + 60001).validate(for: profile) }
        #expect(throws: APIError.self) { try response(start + 59999).validate(for: profile) }
        let schedule = try #require(LibraryChannelCatalog.sharedSchedules(valid, clockOffset: 300, items: [:])["201"])
        let date = Date(timeIntervalSince1970: Double(start) / 1000 + 300)
        #expect(schedule.currentProgram(at: date)?.start == date)
        #expect(schedule.currentProgram(at: date.addingTimeInterval(60))?.start == date.addingTimeInterval(60))
    }

    @Test func etvRequestsAreScopedToTheActiveProfileAndBypassTheResponseCache() async throws {
        let http = GuideHTTP()
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://etv.example.invalid")
        client.accessToken = "fixture"
        let service = JellyfinLibraryService(client: client)
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let guide = try await service.etvGuide(for: profile)
        #expect(guide?.channels.first?.programs.first?.itemId == nil)
        #expect(guide?.channels.first?.programs.last?.itemId == "film")
        #expect(http.paths == ["/Mediaflow/v1/capabilities", "/Mediaflow/v1/etv"])
        let titles = try await service.etvTitles(ids: try #require(guide).titleIDs, for: profile)
        #expect(Set(titles.keys) == ["film"])
        #expect(titles["film"]?.serverID == profile.serverID)
        await #expect(throws: APIError.self) {
            _ = try await service.etvGuide(for: .init(serverID: "server", userID: "wrong"))
        }
        client.accessToken = "legacy"
        http.hasETV = false
        let legacy = try await service.etvGuide(for: profile)
        #expect(legacy == nil && http.paths.last == "/Mediaflow/v1/capabilities")
    }

    private final class GuideHTTP: HTTPClientProtocol, @unchecked Sendable {
        var paths: [String] = []
        var hasETV = true
        func request<T: Decodable & Sendable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String],
                                              responseType: T.Type) async throws -> T {
            paths.append(endpoint.path)
            let json: String
            if endpoint.path == "/Mediaflow/v1/capabilities" {
                json = hasETV ? #"{"apiVersion":1,"features":["etv"]}"# : #"{"apiVersion":1,"features":[]}"#
            } else if endpoint.path == "/Users/viewer/Items" {
                #expect(endpoint.requiresAuth && endpoint.bypassesResponseCache)
                let query = endpoint.queryItems ?? []
                #expect(query.contains(URLQueryItem(name: "Ids", value: "film")))
                #expect(query.contains(URLQueryItem(name: "EnableUserData", value: "false")))
                json = """
                {"TotalRecordCount":2,"Items":[
                    {"Id":"film","Name":"Title","Type":"Movie","RunTimeTicks":35000000},
                    {"Id":"other","Name":"Unrequested","Type":"Movie","RunTimeTicks":35000000}]}
                """
            } else {
                #expect(endpoint.path == "/Mediaflow/v1/etv")
                #expect(endpoint.bypassesResponseCache && !endpoint.followsRedirects)
                #expect(endpoint.requiresAuth && endpoint.queryItems == nil)
                json = """
                {"serverId":"server","viewerId":"viewer","serverTimeMs":100000,"ready":true,
                 "channels":[{"number":"201","programs":[{"startMs":90000,"endMs":150000,"itemId":null},
                                                        {"startMs":150000,"endMs":210000,"itemId":"film"}]}]}
                """
            }
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        }
        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            throw APIError.invalidResponse
        }
        func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            throw APIError.invalidResponse
        }
    }

    final class Library: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        var guides: [String: ETVGuide] = [:]
        var beforeGuide: (() async -> Void)?
        var guideError: APIError?
        var beforeTitles: (([String]) async -> Void)?
        var pageSize = 1
        func etvGuide(for profile: ProfileKey) async throws -> ETVGuide? {
            let result = guides[profile.userID]
            await beforeGuide?()
            if let guideError { throw guideError }
            return result
        }
        var items: [String: [JellyfinItem]] = [:]
        var favoriteIDs: [String: Set<String>] = [:]
        var collections: [JellyfinItem] = []
        var members: [String: [JellyfinItem]] = [:]
        var requests: [ItemQuery] = []
        var beforeLibraries: (() async -> Void)?
        var librariesError: APIError?
        func getLibraries(userID: String) async throws -> [JellyfinLibrary] {
            await beforeLibraries?()
            if let librariesError { throw librariesError }
            return [.init(id: "m", name: "Movies", collectionType: "movies", imageTags: nil)]
        }
        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            requests.append(query)
            var result = items[userID] ?? []
            if let ids = query.ids {
                await beforeTitles?(ids)
                result = result.filter { ids.contains(ETVGuide.key($0.id)) }
            }
            if query.includeItemTypes == [.boxSet] { result = collections }
            if let parent = query.parentID, let contents = members[parent] { result = contents }
            if query.isFavorite == true { result = result.filter { favoriteIDs[userID]?.contains($0.id) == true } }
            // Exercise a server returning short pages.
            let page = Array(result.dropFirst(query.startIndex ?? 0).prefix(pageSize))
            return .init(items: page, totalRecordCount: result.count)
        }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] { [] }
    }

    @Test func etvCacheOpensBeforeNetworkAndRefreshesWhileFullLibraryIsSuspended() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cache = FilterCache(directory: directory, writesAsynchronously: true)
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let library = Library()
        let current = try item("first", "Movie", ["MediaSources": [["Id": "source", "Path": "private-data"]],
                                                   "UserData": ["IsFavorite": true], "Genres": ["Comedy"]])
        let next = try item("next")
        let replacement = try item("new")
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        func guide(_ first: String?) -> ETVGuide {
            .init(serverId: profile.serverID, viewerId: profile.userID, serverTimeMs: now, ready: true, channels: [
                .init(number: "201", programs: [
                    .init(startMs: now - 120000, endMs: now + 60000, itemId: first),
                    .init(startMs: now + 60000, endMs: now + 120000, itemId: nil),
                    .init(startMs: now + 120000, endMs: now + 180000, itemId: next.id)
                ])
            ])
        }
        library.items["viewer"] = [current, next, try item("unrelated")]
        library.guides["viewer"] = guide(current.id)
        let first = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await first.reload(using: library)
        let channel = try #require(first.playableChannels.first { $0.sourceNumber == "201" })
        let expected = first.schedule(for: channel).programs(at: .now, count: 10)
        #expect(expected.count == 3)
        #expect(cache.librarySchedule(identity: identity)?.lineups[channel.id] == nil)
        let snapshot = try #require(cache.etvSchedule(identity: identity))
        #expect(Set(snapshot.items.keys) == ["first", "next"])
        #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("private-data"))
        cache.flush()
        // Opening just the ETV file must be sufficient, even if the personal cache is absent.
        cache.removeLibrarySchedule(identity: identity)
        let disk = FilterCache(directory: directory)
        let reopened = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: disk)
        await reopened.restoreSavedSchedule()
        #expect(reopened.hasSchedule && reopened.hasSharedETV && !reopened.hasLoadedCatalog)
        let restored = reopened.schedule(for: channel).programs(at: .now, count: 10)
        #expect(restored.map(\.start) == expected.map(\.start))
        #expect(restored.map(\.end) == expected.map(\.end))
        #expect(restored.first?.item.id == current.id && restored.first?.item.serverID == profile.serverID)
        #expect(restored.first?.item.userData == nil && restored.first?.item.mediaSources == nil)
        #expect(restored.dropFirst().first?.isUnavailable == true)
        for other in [ProfileKey(serverID: "another", userID: profile.userID),
                      ProfileKey(serverID: profile.serverID, userID: "another")] {
            let unrelated = LibraryChannelStore(profile: other, defaults: defaults, scheduleCache: disk)
            await unrelated.restoreSavedSchedule()
            #expect(!unrelated.hasSharedETV && !unrelated.hasSchedule)
        }
        let (enteredGuide, guideStarted) = AsyncStream<Void>.makeStream()
        let (resumeGuide, guideReady) = AsyncStream<Void>.makeStream()
        let (enteredLibrary, libraryStarted) = AsyncStream<Void>.makeStream()
        let (resumeLibrary, libraryReady) = AsyncStream<Void>.makeStream()
        library.beforeGuide = {
            guideStarted.finish()
            for await _ in resumeGuide { break }
        }
        library.beforeLibraries = {
            libraryStarted.finish()
            for await _ in resumeLibrary { break }
        }
        library.requests = []
        library.guides["viewer"] = guide(replacement.id)
        library.items["viewer"] = [replacement, next]
        let refresh = Task { await reopened.reload(using: library) }
        var network = enteredGuide.makeAsyncIterator()
        _ = await network.next()
        #expect(reopened.isLoading && !reopened.isLoadingSchedule)
        #expect(reopened.schedule(for: channel).currentProgram(at: .now)?.item.id == current.id)
        guideReady.finish()
        var catalog = enteredLibrary.makeAsyncIterator()
        _ = await catalog.next()
        #expect(!reopened.hasLoadedCatalog)
        #expect(reopened.isLoadingSchedule(for: .favorites))
        #expect(!reopened.isLoadingSchedule(for: channel))
        #expect(reopened.schedule(for: channel).currentProgram(at: .now)?.item.id == replacement.id)
        #expect(library.requests.compactMap(\.ids) == [[replacement.id]])
        #expect(disk.etvSchedule(identity: identity)?.items[current.id] == nil)
        libraryReady.finish()
        await refresh.value
        #expect(reopened.hasLoadedCatalog)
        #expect(!reopened.isLoadingSchedule(for: .favorites))
        #expect(reopened.schedule(for: channel).currentProgram(at: .now)?.item.id == replacement.id)
    }

    @Test func etvColdStartShowsAllCurrentProgramsBeforeLaterBatchesAndBeforeLibraries() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let cache = FilterCache(directory: directory)
        let library = Library()
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let numbers = LibraryChannelCatalog.baseChannels.compactMap(\.sourceNumber)
        let channels = numbers.map { number in
            let programs: [ETVGuide.Program] = (0..<85).map { index in
                let start = now - 900000 + Int64(index) * 7200000
                return .init(startMs: start, endMs: start + 7200000, itemId: "v\(number)x\(index % 24)")
            }
            return ETVGuide.Channel(number: number, programs: programs)
        }
        let guide = ETVGuide(serverId: "server", viewerId: "viewer", serverTimeMs: now, ready: true, channels: channels)
        library.guides["viewer"] = guide
        library.pageSize = 50
        library.items["viewer"] = try guide.titleIDs.map { try item($0) }
        let store = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (resume, ready) = AsyncStream<Void>.makeStream()
        let nextBatch = guide.titleIDs[50]
        library.beforeTitles = { ids in
            if ids.first == nextBatch {
                started.finish()
                for await _ in resume { break }
            }
        }
        let refresh = Task { await store.reload(using: library) }
        var waiter = entered.makeAsyncIterator()
        _ = await waiter.next()
        #expect(!store.hasLoadedCatalog && store.hasSchedule && !store.isLoadingSchedule)
        #expect(store.playableChannels.count == numbers.count)
        let interrupted = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await interrupted.restoreSavedSchedule()
        #expect(interrupted.playableChannels.count == numbers.count)
        for channel in store.playableChannels {
            let schedule = store.schedule(for: channel)
            #expect(schedule.isShared)
            let pair = schedule.programs(at: .now, count: 2)
            #expect(pair.count == 2 && pair.allSatisfy { !$0.isUnavailable })
            let saved = interrupted.schedule(for: channel)
            #expect(saved.itemCount == schedule.itemCount)
            #expect(saved.programs(at: .now, count: 2).map(\.item.id) == pair.map(\.item.id))
        }
        ready.finish()
        await refresh.value
        #expect(store.channels.last == .favorites)
        let batches = library.requests.filter { $0.ids != nil }
        #expect(batches.allSatisfy { ($0.ids?.count ?? 0) <= 50 && $0.bypassesResponseCache })
        #expect(batches.flatMap { $0.ids ?? [] } == guide.titleIDs)
        let reopened = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        let clock = ContinuousClock()
        let duration = await clock.measure { await reopened.restoreSavedSchedule() }
        #expect(reopened.playableChannels.filter { reopened.isShared($0) }.count == numbers.count)
        #expect(reopened.schedule(for: LibraryChannelCatalog.baseChannels[0]).itemCount == 85)
        print("ETV cached guide, \(numbers.count) channels, \(numbers.count * 85) programs, \(duration)")
    }

    @Test func etvCacheHonorsExpiryRedactionsTemporaryFailuresAndAccessDenial() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cache = FilterCache(directory: directory)
        let profile = ProfileKey(serverID: "server", userID: "me")
        let identity = CacheIdentity(serverID: "server", userID: "me")
        let library = Library()
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        func guide(_ id: String?) -> ETVGuide {
            .init(serverId: "server", viewerId: "me", serverTimeMs: now, ready: true, channels: [
                .init(number: "201", programs: [.init(startMs: now - 1000, endMs: now + 60000, itemId: id)])
            ])
        }
        library.guides["me"] = guide("movie")
        library.items["me"] = [try item("movie")]
        library.librariesError = .timeout
        let store = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await store.reload(using: library)
        let channel = try #require(store.playableChannels.first)
        #expect(!store.hasLoadedCatalog && store.isShared(channel))
        let initial = try #require(cache.etvSchedule(identity: identity))
        let expired = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await expired.restoreSavedSchedule(now: initial.fetchedAt.addingTimeInterval(GuideAxis.defaultSpan))
        #expect(!expired.hasSchedule && !expired.hasSharedETV)
        library.guideError = .timeout
        await store.reload(using: library)
        #expect(store.schedule(for: channel).currentProgram(at: .now)?.item.id == "movie")
        #expect(cache.etvSchedule(identity: identity)?.fetchedAt == initial.fetchedAt)
        library.guideError = nil
        library.guides["me"] = guide(nil)
        await store.reload(using: library)
        #expect(store.schedule(for: channel).currentProgram(at: .now)?.isUnavailable == true)
        #expect(cache.etvSchedule(identity: identity)?.items.isEmpty == true)
        library.guideError = .httpError(statusCode: 403, data: nil)
        await store.reload(using: library)
        #expect(!store.hasSharedETV && !store.hasSchedule)
        #expect(cache.etvSchedule(identity: identity) == nil)
    }

    @Test func savedProgrammeOpensBeforeJellyfinAndIsReplacedByTheRefreshedLineup() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cache = FilterCache(directory: directory)
        let profile = ProfileKey(serverID: "server", userID: "user")
        let library = Library()
        let comedy = try item("comedy", "Movie", ["RunTimeTicks": 36_000_000_000, "Genres": ["Comedy"],
                                                  "CommunityRating": 8, "UserData": ["IsFavorite": true],
                                                  "MediaSources": [["Id": "source", "Path": "metadata-only-test"]]])
        let film = try item("film", "Movie", ["RunTimeTicks": 24_000_000_000])
        library.items[profile.userID] = [comedy, film]
        let anchor = Date(timeIntervalSinceReferenceDate: 750_000_000.123456)
        let channel = LibraryChannel(name: "Local channel", source: .lineup([film.id, comedy.id, film.id]),
                                     order: .guideOrder, anchor: anchor)
        let original = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        original.save(channel)
        await original.reload(using: library)
        let start = anchor.addingTimeInterval(35)
        let window = start..<start.addingTimeInterval(GuideAxis.defaultSpan)
        let expected = original.schedule(for: channel).programs(in: window)
        #expect(expected.count > 2)

        let reopened = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await reopened.restoreSavedSchedule()
        #expect(reopened.hasSchedule && !reopened.hasLoadedCatalog)
        #expect(reopened.genre(for: channel) == "Комедия")
        #expect(reopened.playableChannels.contains { $0.id == "builtin.15" })
        let savedProgrammes = reopened.schedule(for: channel).programs(in: window)
        #expect(savedProgrammes.map(\.item.id) == expected.map(\.item.id))
        #expect(savedProgrammes.map(\.start) == expected.map(\.start))
        #expect(savedProgrammes.map(\.end) == expected.map(\.end))
        let restoredComedy = try #require(reopened.schedule(for: .favorites).programs(at: start, count: 1).first?.item)
        #expect(restoredComedy.id == comedy.id)
        #expect(restoredComedy.genres == comedy.genres)
        #expect(restoredComedy.serverID == profile.serverID)
        #expect(restoredComedy.mediaSources == nil && restoredComedy.userData == nil)
        var draft = channel
        draft.source = .item("missing")
        #expect(reopened.schedule(for: draft).itemCount == 0)

        for other in [ProfileKey(serverID: "different", userID: profile.userID),
                      ProfileKey(serverID: profile.serverID, userID: "different")] {
            let unrelated = LibraryChannelStore(profile: other, defaults: defaults, scheduleCache: cache)
            await unrelated.restoreSavedSchedule()
            #expect(!unrelated.hasSchedule && unrelated.playableChannels.isEmpty)
        }

        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (resume, resumeContinuation) = AsyncStream<Void>.makeStream()
        library.beforeLibraries = {
            enteredContinuation.finish()
            for await _ in resume { break }
        }
        library.items[profile.userID] = [film]
        let refresh = Task { await reopened.reload(using: library) }
        var entry = entered.makeAsyncIterator()
        _ = await entry.next()
        #expect(reopened.isLoading && !reopened.isLoadingSchedule)
        #expect(reopened.schedule(for: channel).itemCount == 3)
        resumeContinuation.finish()
        await refresh.value
        #expect(reopened.hasLoadedCatalog)
        #expect(reopened.schedule(for: channel).cycleItems.map(\.id) == [film.id, film.id])
        #expect(reopened.schedule(for: .favorites).itemCount == 0)

        let nextLaunch = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await nextLaunch.restoreSavedSchedule()
        #expect(nextLaunch.schedule(for: channel).cycleItems.map(\.id) == [film.id, film.id])
    }

    @Test func savedProgrammeExpiresAndSurvivesOnlyTemporaryRefreshFailures() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cache = FilterCache(directory: directory)
        let profile = ProfileKey(serverID: "server", userID: "user")
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let channel = LibraryChannel(name: "Channel", source: .item("film"))
        let library = Library()
        library.items[profile.userID] = [try item("film")]
        let store = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        store.save(channel)
        await store.reload(using: library)

        let expired = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await expired.restoreSavedSchedule(now: .now.addingTimeInterval(GuideAxis.defaultSpan))
        #expect(!expired.hasSchedule && expired.playableChannels.isEmpty)

        let reopened = LibraryChannelStore(profile: profile, defaults: defaults, scheduleCache: cache)
        await reopened.restoreSavedSchedule()
        library.librariesError = .serverUnreachable
        await reopened.reload(using: library)
        #expect(reopened.schedule(for: channel).itemCount == 1)
        #expect(reopened.errorMessage == nil)
        #expect(cache.librarySchedule(identity: identity) != nil)

        library.librariesError = .httpError(statusCode: 403, data: nil)
        await reopened.reload(using: library)
        #expect(!reopened.hasSchedule && reopened.playableChannels.isEmpty)
        #expect(reopened.errorMessage != nil)
        #expect(cache.librarySchedule(identity: identity) == nil)
    }

    @Test func sameServerLoadsFavoritesForEachUserAndRefetchesChanges() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = Library()
        library.items["me"] = [try item("a"), try item("b", "Movie", ["UserData": ["IsFavorite": true]])]
        library.items["you"] = [try item("c", "Movie", ["UserData": ["IsFavorite": true]])]
        let me = LibraryChannelStore(profile: .init(serverID: "s", userID: "me"), defaults: defaults)
        let you = LibraryChannelStore(profile: .init(serverID: "s", userID: "you"), defaults: defaults)
        await me.reload(using: library)
        await you.reload(using: library)
        func current(_ store: LibraryChannelStore) -> String? {
            store.schedule(for: .favorites).programs(at: .now, count: 1).first?.item.id
        }
        #expect(current(me) == "b")
        #expect(current(you) == "c")
        library.favoriteIDs["me"] = ["a"]
        await me.reload(using: library)
        #expect(current(me) == "a")
        #expect(current(you) == "c")
        library.favoriteIDs["me"] = []
        await me.reload(using: library)
        #expect(current(me) == nil)
    }

    @Test func collectionsResolveOnDemandAndExpandOnlyAccessibleSeriesMembers() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = Library()
        library.items["me"] = [try item("film"), try item("episode", "Episode", ["SeriesId": "show"])]
        library.collections = [try item("box", "BoxSet"), try item("nested", "BoxSet")]
        library.members["box"] = [try item("show", "Series"), try item("nested", "BoxSet")]
        library.members["nested"] = [try item("box", "BoxSet"), try item("film"), try item("no-access")]
        let store = LibraryChannelStore(profile: .init(serverID: "s", userID: "me"), defaults: defaults)
        await store.reload(using: library)
        #expect(library.requests.allSatisfy { $0.parentID == "m" })
        let list = try await store.loadCollections(using: library)
        let box = try #require(list.first)
        let selection = try await store.collectionSource(box, using: library)
        #expect(selection == .collection(id: "box", name: "box", itemIDs: ["episode", "film"]))
        let guide = store.schedule(for: .init(name: "Box", source: selection))
        #expect(guide.itemCount == 2)
    }

    @Test func definitionsOrderAndLogoRoundTripOnlyForTheirServerAndProfile() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ProfileKey(serverID: "one", userID: "me")
        let store = LibraryChannelStore(profile: profile, defaults: defaults)
        let draft = LibraryChannel(name: "Мой канал", symbol: "star", logoData: Data([1, 2, 3]), source: .item("x"))
        store.save(draft)
        store.move(id: draft.id, by: -1)
        store.setHidden(true, id: LibraryChannel.favoritesID)
        let restored = LibraryChannelStore(profile: profile, defaults: defaults)
        #expect(restored.channels.first == draft)
        #expect(restored.channels.last?.isHidden == true)
        for other in [ProfileKey(serverID: "one", userID: "you"), ProfileKey(serverID: "two", userID: "me")] {
            #expect(LibraryChannelStore(profile: other, defaults: defaults).channels == [.favorites])
        }
    }
}
