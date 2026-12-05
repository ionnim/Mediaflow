import Testing
@testable import Mediaflow

/// A hold chooses one action before the tap recognizer can receive the same Select press.
@Suite("A held Select press")
struct SelectHoldTests {

    private let rows = SubtitleMenuLayout.rows(streams: [], supportsSecondary: false, supportsSearch: false)
        + [.track(streamIndex: 3), .track(streamIndex: 7)]

    @Test func aHoldOverAnExternalSubtitleDeletesIt() {
        // rows: [.off, .track(3), .track(7)], and 7 is the external one
        #expect(PlayerHostController.selectHold(dropdown: .subtitle(highlighted: 2), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: true)
                == .deleteSubtitle(streamIndex: 7))
    }

    @Test func aHoldDuringPlaybackWithoutAnotherActionIsIgnored() {
        #expect(PlayerHostController.selectHold(dropdown: .none, rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: true) == .ignore)
    }

    @Test func aHoldWithNoMenuCanStillConfirmAPendingScrub() {
        #expect(PlayerHostController.selectHold(dropdown: .none, rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: false) == .click)
    }

    @Test func aHoldOverAnEmbeddedTrackOrOffIsAClick() {
        #expect(PlayerHostController.selectHold(dropdown: .subtitle(highlighted: 1), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: false) == .click)
        #expect(PlayerHostController.selectHold(dropdown: .subtitle(highlighted: 0), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: false) == .click)
    }

    @Test func aHoldInAnAudioOrSpeedMenuIsAClick() {
        #expect(PlayerHostController.selectHold(dropdown: .audio(highlighted: 2), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: true) == .click)
        #expect(PlayerHostController.selectHold(dropdown: .speed(highlighted: 2), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: true) == .click)
    }

    @Test func aStaleHighlightPastTheRowsIsAClick() {
        #expect(PlayerHostController.selectHold(dropdown: .subtitle(highlighted: 9), rows: rows,
                                                externalStreamIndices: [7], ignoresPlaybackHold: false) == .click)
    }
}
