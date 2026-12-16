import Foundation
import Testing
@testable import Mediaflow

/// The detail pages use the watch state for the primary action and show the time for its target.
struct PlayActionStateTests {
    private let russian = Locale(identifier: "ru_RU")
    private let minute: Int64 = 600_000_000

    @Test func nothingStartedIsFresh() {
        #expect(PlayActionState.resolve(positionTicks: nil, isPlayed: false) == .fresh)
        #expect(PlayActionState.resolve(positionTicks: 0, isPlayed: false) == .fresh)
    }

    @Test func aPositionIsAResume() {
        #expect(PlayActionState.resolve(positionTicks: 42, isPlayed: false) == .resume)
    }

    @Test func watchedWithoutAPositionIsAReplay() {
        #expect(PlayActionState.resolve(positionTicks: nil, isPlayed: true) == .again)
        #expect(PlayActionState.resolve(positionTicks: 0, isPlayed: true) == .again)
    }

    /// The case the resume capsule had to learn in upstream #99: Jellyfin writes "watched" and a new
    /// position together on a re-watch, and an item that is both is being watched NOW. Reading the
    /// flag first would label a re-watch "Play Again" while its own progress bar was filling.
    @Test func watchedAndPartwayAgainIsAResume() {
        #expect(PlayActionState.resolve(positionTicks: 42, isPlayed: true) == .resume)
    }

    @Test func movieLabelUsesTheEffectiveResumePosition() {
        var movie = JellyfinItem(id: "movie", name: "Movie", type: .movie, runTimeTicks: 121 * minute)
        #expect(PlayActionState.buttonLabel(for: movie, locale: russian) == "2ч 1м")

        movie.setResumePosition(72 * minute)
        #expect(PlayActionState.buttonLabel(for: movie, locale: russian) == "49м")
        #expect(PlayActionState.buttonLabel(for: movie, positionTicks: 0, locale: russian) == "2ч 1м")

        movie.setResumePosition(121 * minute)
        #expect(movie.userData?.played == true)
        #expect(PlayActionState.buttonLabel(for: movie, locale: russian) == "2ч 1м")
    }

    @Test func episodeLabelPutsTheTimeBeforeTheEpisodeNumber() {
        let episode = JellyfinItem(id: "episode", name: "Episode", type: .episode,
                                   parentIndexNumber: 2, indexNumber: 5, runTimeTicks: 49 * minute)
        #expect(PlayActionState.buttonLabel(for: episode, locale: russian) == "49м · S2,E5")
        #expect(PlayActionState.buttonLabel(for: episode, positionTicks: 49 * minute - 1, locale: russian) == "1м · S2,E5")
    }

    @Test func episodeWithNoRuntimeStillShowsItsNumber() {
        let episode = JellyfinItem(id: "episode", name: "Special", type: .episode, indexNumber: 5)
        #expect(PlayActionState.buttonLabel(for: episode, locale: russian) == "E5")
        #expect(PlayActionState.buttonLabel(for: nil, locale: russian).isEmpty)
    }
}
