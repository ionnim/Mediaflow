import Testing
#if os(tvOS)
import CoreGraphics
import Foundation
#endif
@testable import Mediaflow

struct NextEpisodePolicyTests {

    // MARK: - Trigger window

    @Test func noOutroMarkerOpensThirtySecondsFromTheEnd() {
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: nil, sourceTime: 100, remainingSeconds: 45) == false)
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: nil, sourceTime: 100, remainingSeconds: 25) == true)
    }

    @Test func noOutroMarkerWindowIsStrictlyUnderThirty() {
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: nil, sourceTime: 100, remainingSeconds: 30) == false)
    }

    @Test func outroMarkerOpensAtItsStart() {
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: 1200, sourceTime: 1199, remainingSeconds: 200) == false)
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: 1200, sourceTime: 1200, remainingSeconds: 200) == true)
    }

    /// With a marker present the 30s fallback must not fire: a short outro would otherwise open the
    /// overlay before the credits it was meant to sit on.
    @Test func outroMarkerSupersedesTheRemainingFallback() {
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: 1200, sourceTime: 1100, remainingSeconds: 10) == false)
    }

    /// The cancel latch is scoped to one pass through the window: scrubbing back out of it clears the
    /// cancel, so playing forward again re-triggers overlay + auto-advance.
    @Test func scrubbingOutOfTheWindowLeavesTheCancelScope() {
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: nil, sourceTime: 600, remainingSeconds: 900) == false)
        #expect(NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: 1200, sourceTime: 600, remainingSeconds: 900) == false)
    }

    // MARK: - End-of-playback routing

    private func outcome(
        hasStartedPlaying: Bool = true,
        pictureInPictureActive: Bool = false,
        pictureInPictureCanAdvance: Bool = true,
        hasNextEpisode: Bool = true,
        advanceCancelled: Bool = false,
        overlayDismissed: Bool = false,
        cardEnabled: Bool = true,
        autoplayEnabled: Bool = true,
        countdownEnabled: Bool = true,
        countdownRunning: Bool = false,
        overlayVisible: Bool = false
    ) -> NextEpisodePolicy.EndOfPlaybackOutcome {
        NextEpisodePolicy.endOfPlaybackOutcome(
            hasStartedPlaying: hasStartedPlaying,
            pictureInPictureActive: pictureInPictureActive,
            pictureInPictureCanAdvance: pictureInPictureCanAdvance,
            hasNextEpisode: hasNextEpisode,
            advanceCancelled: advanceCancelled,
            overlayDismissed: overlayDismissed,
            cardEnabled: cardEnabled,
            autoplayEnabled: autoplayEnabled,
            countdownEnabled: countdownEnabled,
            countdownRunning: countdownRunning,
            overlayVisible: overlayVisible
        )
    }

    @Test func endBeforeFirstFrameIsIgnored() {
        #expect(outcome(hasStartedPlaying: false) == .ignore)
    }

    @Test func movieEndDismissesThePlayer() {
        #expect(outcome(hasNextEpisode: false) == .dismissPlayer)
    }

    @Test func episodeEndStartsTheAdvance() {
        #expect(outcome() == .showOverlayAndAdvance)
    }

    @Test func runningCountdownOwnsTheAdvance() {
        #expect(outcome(countdownRunning: true) == .ignore)
    }

    /// Regression: a cancelled advance used to match no branch at all, leaving the player open on a
    /// terminal engine session (seek and play are no-ops in `.ended`), i.e. a dead screen. A rejected
    /// next episode means "no successor for this session", so it routes like a movie's end.
    @Test func cancelledAdvanceDismissesThePlayer() {
        #expect(outcome(advanceCancelled: true) == .dismissPlayer)
    }

    @Test func cancelledAdvanceDismissesEvenWithACountdownStillRegistered() {
        #expect(outcome(advanceCancelled: true, countdownRunning: true) == .dismissPlayer)
    }

    /// The queue-exhausted overlay is already on screen; end-of-media must not dismiss out from under it.
    @Test func visibleOverlayWithoutASuccessorHoldsThePlayer() {
        #expect(outcome(hasNextEpisode: false, overlayVisible: true) == .ignore)
    }

    @Test func pipAdvancesInPlaceWhenTheBackendCan() {
        #expect(outcome(pictureInPictureActive: true) == .showOverlayAndAdvance)
    }

    @Test func pipClosesWhenTheBackendCannotAdvance() {
        #expect(outcome(pictureInPictureActive: true, pictureInPictureCanAdvance: false)
                == .endPictureInPicture)
    }

    @Test func pipClosesOnACancelledAdvance() {
        #expect(outcome(pictureInPictureActive: true, advanceCancelled: true) == .endPictureInPicture)
    }

    @Test func pipClosesAtRealEndOfContent() {
        #expect(outcome(pictureInPictureActive: true, hasNextEpisode: false) == .endPictureInPicture)
    }

    // MARK: - Dismissed card (upstream #67)

    /// Closing the card mid-episode only takes it off the screen: the credits play out and the switch
    /// still happens at the end. It used to route like a rejected successor, so the player closed and
    /// left the user on the finished episode's detail page.
    @Test func dismissedCardStillAdvancesAtTheEnd() {
        #expect(outcome(overlayDismissed: true) == .advanceWithoutOverlay)
    }

    /// With autoplay off the card IS the whole offer, so dismissing it rejects the successor and the
    /// session ends like a movie's.
    @Test func dismissedCardWithAutoplayOffEndsTheSession() {
        #expect(outcome(overlayDismissed: true, autoplayEnabled: false) == .dismissPlayer)
    }

    @Test func dismissedCardWithoutASuccessorStillEndsTheSession() {
        #expect(outcome(hasNextEpisode: false, overlayDismissed: true) == .dismissPlayer)
    }

    /// A cancel taken ON the terminal `.ended` state stays a rejection, whatever the settings say.
    @Test func terminalCancelOutranksTheDismissedCard() {
        #expect(outcome(advanceCancelled: true, overlayDismissed: true) == .dismissPlayer)
    }

    // MARK: - Card switched off

    /// Autoplay on, card off: the episode plays out and the successor follows at the real end,
    /// with no card at the seam.
    @Test func cardOffAdvancesAtTheEnd() {
        #expect(outcome(cardEnabled: false) == .advanceWithoutOverlay)
    }

    /// Autoplay off, card off: nothing is offered, so the player closes like at a movie's end and the
    /// viewer lands back on the series page.
    @Test func cardOffWithAutoplayOffEndsTheSession() {
        #expect(outcome(cardEnabled: false, autoplayEnabled: false) == .dismissPlayer)
    }

    @Test func cardOffWithoutASuccessorEndsTheSession() {
        #expect(outcome(hasNextEpisode: false, cardEnabled: false) == .dismissPlayer)
    }

    @Test func cardOffInPiPAdvancesInPlace() {
        #expect(outcome(pictureInPictureActive: true, cardEnabled: false) == .advanceWithoutOverlay)
    }

    @Test func cardOffWithAutoplayOffClosesPiP() {
        #expect(outcome(pictureInPictureActive: true, cardEnabled: false, autoplayEnabled: false)
                == .endPictureInPicture)
    }

    // MARK: - Countdown switched off (upstream #67)

    /// Countdown off: the card sits there without a timer while the credits run, and the switch fires
    /// at the real end without flashing the card again.
    @Test func countdownOffAdvancesWithoutTheCardAtTheEnd() {
        #expect(outcome(countdownEnabled: false) == .advanceWithoutOverlay)
    }

    /// Autoplay off outranks the countdown switch: nothing advances, the card parks for a manual pick.
    @Test func countdownOffWithAutoplayOffParksTheCard() {
        #expect(outcome(autoplayEnabled: false, countdownEnabled: false) == .showOverlayAndAdvance)
    }

    @Test func countdownOffInPiPAdvancesInPlace() {
        #expect(outcome(pictureInPictureActive: true, countdownEnabled: false) == .advanceWithoutOverlay)
    }

    @Test func countdownOffWithoutASuccessorEndsTheSession() {
        #expect(outcome(hasNextEpisode: false, countdownEnabled: false) == .dismissPlayer)
    }

    /// The default path is untouched: card plus countdown at the seam.
    @Test func defaultsStillShowTheCardAndCountDown() {
        #expect(outcome() == .showOverlayAndAdvance)
    }

    // MARK: - Countdown arming (upstream #133)

    private func start(
        anchor: NextEpisodePolicy.CountdownAnchor = .outro,
        lengthSeconds: Int = 15,
        remainingSeconds: Double
    ) -> Int? {
        NextEpisodePolicy.countdownStart(
            anchor: anchor, lengthSeconds: lengthSeconds, remainingSeconds: remainingSeconds)
    }

    /// The whole point of the end anchor: minutes of credits pass with the card up and no ring, so the
    /// switch cannot land before the last frame.
    @Test func endAnchorStaysUnarmedThroughLongCredits() {
        #expect(start(anchor: .end, remainingSeconds: 120) == nil)
        #expect(start(anchor: .end, remainingSeconds: 15.5) == nil)
    }

    @Test func endAnchorArmsWithTheSecondsActuallyLeft() {
        #expect(start(anchor: .end, remainingSeconds: 15) == 15)
        #expect(start(anchor: .end, remainingSeconds: 4) == 4)
    }

    /// Rounding down would fire the switch a second early, which is the clipping this fixes, one second
    /// at a time.
    @Test func theSeedRoundsUp() {
        #expect(start(anchor: .end, remainingSeconds: 12.1) == 13)
        #expect(start(anchor: .end, remainingSeconds: 0.4) == 1)
    }

    /// The outro anchor is the old behaviour and keeps it: the ring starts at the marker and the credits
    /// are cut wherever it runs out.
    @Test func outroAnchorArmsAtOnce() {
        #expect(start(anchor: .outro, remainingSeconds: 120) == 15)
    }

    /// Short credits: a countdown longer than what is left would park a frozen last frame until it fires,
    /// so it is capped and the two anchors converge.
    @Test func outroAnchorNeverOutlivesTheSource() {
        #expect(start(anchor: .outro, remainingSeconds: 8) == 8)
        #expect(start(anchor: .outro, remainingSeconds: 7.2) == 8)
    }

    /// Off is the absence of a countdown, never a zero-second one: a zero-second countdown at the outro
    /// anchor would be an instant jump, which is what `autoSkipOutro` already does.
    @Test func lengthZeroNeverArms() {
        #expect(start(anchor: .outro, lengthSeconds: 0, remainingSeconds: 120) == nil)
        #expect(start(anchor: .end, lengthSeconds: 0, remainingSeconds: 3) == nil)
    }

    /// No marker means no credits to anchor to. Honouring the credits preference there would arm at the
    /// 30s fallback window and cut the last quarter minute out of the episode itself.
    @Test func withoutAMarkerTheAnchorIsAlwaysTheEnd() {
        #expect(NextEpisodePolicy.effectiveAnchor(preferred: .outro, hasOutroMarker: false) == .end)
        #expect(NextEpisodePolicy.effectiveAnchor(preferred: .end, hasOutroMarker: false) == .end)
    }

    @Test func withAMarkerThePreferenceDecides() {
        #expect(NextEpisodePolicy.effectiveAnchor(preferred: .outro, hasOutroMarker: true) == .outro)
        #expect(NextEpisodePolicy.effectiveAnchor(preferred: .end, hasOutroMarker: true) == .end)
    }

    @Test func nothingArmsAtOrPastTheEnd() {
        #expect(start(anchor: .outro, remainingSeconds: 0) == nil)
        #expect(start(anchor: .end, remainingSeconds: -2) == nil)
    }
}

#if os(tvOS)
@MainActor
struct TVPostPlayTests {
    private let credits = MediaSegment(id: "credits", itemId: "ep", type: .outro,
                                      startTicks: 1_200 * 10_000_000, endTicks: 1_270 * 10_000_000)

    @Test func markerUsesSourceTimeAndLeavesPostCreditsSceneAlone() {
        for type in [ItemType.episode, .movie] {
            func available(_ time: Double) -> Bool {
                TVPostPlayPolicy.isInCredits(type: type, outro: credits, sourceTime: time, position: 100, duration: 120)
            }
            #expect(!available(1199))
            #expect(available(1200))
            #expect(available(1269))
            #expect(!available(1270))
            #expect(!available(.nan))
        }
    }

    @Test func unmarkedFeaturesUseBoundedWindowIndependentOfAutoplay() {
        func available(_ position: Double, duration: Double = 900) -> Bool {
            TVPostPlayPolicy.isInCredits(type: .movie, outro: nil, sourceTime: position,
                                         position: position, duration: duration)
        }
        #expect(!available(720))
        #expect(available(721))
        #expect(available(1316, duration: 1533)) // 21:56, 03:37 remaining
        #expect(!available(1200, duration: 1533))
        #expect(!available(6500, duration: 7200))
        #expect(available(6690, duration: 7200))
        #expect(!available(120, duration: 150))
        #expect(available(121, duration: 150))
        #expect(!TVPostPlayPolicy.isInCredits(type: .episode, outro: nil, sourceTime: 2690,
                                             position: 2690, duration: 2892))
        #expect(TVPostPlayPolicy.isInCredits(type: .episode, outro: nil, sourceTime: 2800,
                                            position: 2800, duration: 2892))
        #expect(!available(900))
        #expect(!available(901))
        #expect(!available(22, duration: 40))
        #expect(!available(30, duration: 0))
        #expect(!available(30, duration: .infinity))
    }

    @Test func namedChapterSupersedesEstimatesButNotServerSegments() {
        let chapters = [ChapterInfo(startPositionTicks: 1_170 * 10_000_000, name: "  ТИТРЫ ", imageTag: nil),
                        ChapterInfo(startPositionTicks: 1_240 * 10_000_000, name: "Эпилог", imageTag: nil)]
        func available(_ time: Double, marker: MediaSegment? = nil) -> Bool {
            TVPostPlayPolicy.isInCredits(type: .movie, outro: marker, sourceTime: time,
                                         position: 100, duration: 120, chapters: chapters)
        }
        #expect(!available(1169))
        #expect(available(1170))
        #expect(!available(1240))
        #expect(!available(1199, marker: credits))
        #expect(available(1241, marker: credits))
    }

    @Test func backAndRecommendationWaitForTheSameSingleEditor() throws {
        let title = try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"next","Name":"Title","Type":"Movie"}"#.utf8))
        for target in [nil, title] {
            var exit = TVPostPlayDeparture()
            let premature = exit.finish()
            let firstChoice = exit.begin(opening: target)
            let repeatedChoice = exit.begin(opening: title)
            let opened = exit.presentRating()
            let reopened = exit.presentRating()
            let repeatedBack = exit.begin(opening: nil)
            let completed = exit.finish()
            #expect(!premature && firstChoice && !repeatedChoice)
            #expect(opened && !reopened && !repeatedBack && completed)
            #expect(exit.destination?.id == target?.id)
            let repeatedDismiss = exit.finish()
            #expect(!repeatedDismiss)
        }
    }

    @Test func noRatingOrTimedOutCheckCannotOpenLateEditor() {
        let next = JellyfinItem(id: "next", name: "Next", type: .movie)
        for target in [nil, next] {
            var exit = TVPostPlayDeparture()
            let started = exit.begin(opening: target)
            let skipped = exit.finish()
            let reopened = exit.presentRating()
            #expect(started && skipped && !reopened)
            #expect(exit.destination?.id == target?.id)
        }
    }

    @Test(arguments: ["Movie", "Series"])
    func automaticRatingRequiresAnUnratedTitle(_ type: String) async throws {
        let id = "1234567890abcdef1234567890abcdef"
        let viewer = "abcdef1234567890abcdef1234567890"
        let title = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"\#(id)","Name":"Title","Type":"\#(type)"}"#.utf8))
        let rated = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"\#(id)","Name":"Title","Type":"\#(type)","UserData":{"Rating":7.5}}"#.utf8))
        let key = try #require(JellyfinEnhancedReviewKey(title))
        func editor(_ rows: String, summary: String = #"{"ratings":{}}"#, enabled: Bool = true) -> DetailReviewsModel {
            let http = JellyfinPasswordAdoptionTests.StubHTTPClient()
            let features = enabled ? #"["reviews"]"# : "[]"
            http.responses["/Mediaflow/v1/capabilities"] = Data(#"{"apiVersion":1,"features":\#(features)}"#.utf8)
            http.responses["/Mediaflow/v1/reviews/items/" + id] = Data(rows.utf8)
            http.responses["/Mediaflow/v1/reviews/ratings"] = Data(summary.utf8)
            let client = JellyfinClient(httpClient: http)
            client.baseURL = URL(string: "https://example.test")
            client.accessToken = "fixture"
            let session = ServerSessionRegistry(activeClient: client, httpClient: http).active
            let service = JellyfinEnhancedReviewsService(client: client, viewerID: viewer) { true }
            return DetailReviewsModel(key: key, session: session, profile: .init(serverID: "test", userID: viewer),
                                      service: service)
        }
        let empty = #"{"reviews":[]}"#
        let mine = #"{"reviews":[{"userId":"\#(viewer)","userName":"Test","rating":3.5}]}"#
        let other = #"{"reviews":[{"userId":"someone","userName":"Test","rating":4}]}"#
        let summary = #"{"ratings":{"\#(id)":{"average":4,"count":3,"personal":3.5}}}"#
        #expect(await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor(other)))
        #expect(await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor(empty, enabled: false)))
        #expect(!(await TVPostPlayPolicy.shouldAskForRating(of: rated, editor: nil)))
        #expect(!(await TVPostPlayPolicy.shouldAskForRating(of: rated, editor: editor(empty))))
        #expect(!(await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor(mine))))
        #expect(!(await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor(empty, summary: summary))))
        #expect(!(await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor("invalid"))))
    }

    @Test func onlyMoviesAndEpisodesCanShrink() {
        for type in [ItemType.tvChannel, .audio, .video, .series, .unknown] {
            #expect(!TVPostPlayPolicy.isInCredits(type: type, outro: credits, sourceTime: 1210,
                                                  position: 1210, duration: 1220))
        }
    }

    @Test func suggestionsAreUniqueLibraryTitlesFromPlaybackServer() throws {
        func item(_ id: String, _ type: String) throws -> JellyfinItem {
            let data = Data(#"{"Id":"\#(id)","Type":"\#(type)","Name":"Title","SeriesId":"series"}"#.utf8)
            return try JSONDecoder().decode(JellyfinItem.self, from: data)
        }
        let episode = try item("episode", "Episode")
        let movie = try item("film", "Movie")
        let entries = try [episode, item("series", "Series"), movie.stamped(serverID: "other"),
                           item("v", "Video"), item("another", "Series"), movie, movie]
        let titles = TVPostPlayPolicy.recommendations(entries, for: episode, serverID: "home")
        #expect(titles.map(\.id) == ["another", "film"])
        #expect(titles.allSatisfy { $0.serverID == "home" })
    }

    @Test func openingAndClosingLandOnTheSameVideoRectangle() {
        for width in [1920.0, 3840.0] {
            let canvas = CGRect(x: 0, y: 0, width: width, height: width * 9 / 16)
            let layout = TVPostPlayLayout(canvas: canvas)
            let centered = canvas.offsetBy(dx: -canvas.midX, dy: -canvas.midY)
            let destination = centered.applying(layout.transform).offsetBy(dx: canvas.midX, dy: canvas.midY)
            #expect(destination == layout.video)
            #expect(canvas.contains(destination))
        }
    }
}
#endif
