import Foundation
import Testing
@testable import Mediaflow

/// The error screen's cursor. It exists because the player's SwiftUI overlay is display-only on tvOS, so
/// a `Button` there is never focusable and the "Back" button on every player error was decorative.
struct PlayerErrorFocusTests {

    @Test func retryIsWhereTheCursorStartsWhenItExists() {
        #expect(PlayerErrorFocus.initial(hasRetry: true) == .retry)
    }

    @Test func withoutARetryTheCursorStartsOnBack() {
        #expect(PlayerErrorFocus.initial(hasRetry: false) == .back)
    }

    @Test func rightMovesToBackAndLeftMovesToRetry() {
        #expect(PlayerErrorFocus.retry.stepped(by: 1, hasRetry: true) == .back)
        #expect(PlayerErrorFocus.back.stepped(by: -1, hasRetry: true) == .retry)
    }

    @Test func endsAreHardStops() {
        #expect(PlayerErrorFocus.back.stepped(by: 1, hasRetry: true) == .back)
        #expect(PlayerErrorFocus.retry.stepped(by: -1, hasRetry: true) == .retry)
    }

    /// Errors that don't offer a retry have one button, so
    /// horizontal presses must not park the cursor on a retry that is not on screen.
    @Test func withoutARetryEveryStepStaysOnBack() {
        #expect(PlayerErrorFocus.back.stepped(by: -1, hasRetry: false) == .back)
        #expect(PlayerErrorFocus.back.stepped(by: 1, hasRetry: false) == .back)
        #expect(PlayerErrorFocus.retry.stepped(by: -1, hasRetry: false) == .back)
    }

    #if os(tvOS)
    @MainActor
    private func makePlayer(_ service: RecordingPlaybackService) throws -> PlayerViewModel {
        let item = try JSONDecoder().decode(
            JellyfinItem.self, from: Data(#"{"Id":"ep","Name":"Episode","Type":"Episode"}"#.utf8))
        return PlayerViewModel(
            item: item, startFromBeginning: false, playbackService: service, userID: "user",
            preferences: PlaybackPreferences(store: UserDefaults(suiteName: "test.retry.\(UUID().uuidString)")!))
    }

    @MainActor
    @Test(arguments: [502, 503, 504])
    func retryRequestsTheSameEpisodeOnlyOnSelect(status: Int) async throws {
        let service = RecordingPlaybackService()
        service.playbackInfoHTTPStatus = status
        let vm = try makePlayer(service)
        defer { vm.stopPlayback() }
        vm.resumeOverrideSeconds = 128
        await vm.startPlayback()
        #expect(vm.errorMessage != nil)
        #expect(vm.canRetryAfterOutage)
        #expect(vm.errorFocus == .retry)
        vm.moveErrorFocus(by: 1)
        #expect(vm.errorFocus == .back)
        #expect(service.playbackInfoRequests == ["ep"])
        vm.moveErrorFocus(by: -1)
        #expect(vm.commitErrorFocus() == .retried)
        #expect(!vm.canRetryAfterOutage)
        await vm.loadTask?.value
        #expect(service.playbackInfoRequests == ["ep", "ep"])
        #expect(vm.resumeOverrideSeconds == 128)
        #expect(vm.pendingSessionCarry == nil)
        #expect(vm.errorFocus == .retry)
        #expect(service.stoppedReports.isEmpty)
    }

    @MainActor
    @Test(arguments: [400, 401, 403, 404, 429])
    func rejectedPlaybackDoesNotOfferRetry(status: Int) throws {
        let vm = try makePlayer(RecordingPlaybackService())
        vm.setStartError(APIError.httpError(statusCode: status, data: nil), engineInfo: nil)
        #expect(!vm.canRetryAfterOutage)
        #expect(vm.errorFocus == .back)
        #expect(vm.commitErrorFocus() == .dismiss)
    }
    #endif
}
