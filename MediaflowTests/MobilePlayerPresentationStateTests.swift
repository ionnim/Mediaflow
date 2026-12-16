import Testing
@testable import Mediaflow

@Suite("Mobile player placement and PiP")
struct MobilePlayerPresentationStateTests {
    typealias State = MobilePlayerPresentationState

    @Test("Both placements survive a complete PiP round trip", arguments: [State.Mode.fullscreen, .mini])
    func roundTrip(mode: State.Mode) {
        var state = State()
        state.setMode(mode)
        state.willStartPiP()
        state.didStartPiP()
        let restoredMode1 = state.restoreRequested()
        #expect(restoredMode1 == mode)
        state.didStopPiP()
        #expect(state.mode == mode)
        #expect(state.pipPhase == .inactive)
        #expect(!state.isEnded)
    }

    @Test("Stopping without restore leaves placement alone and permits later user expansion")
    func stopIsNotAnOpenCommand() {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        state.didStartPiP()
        state.didStopPiP()
        #expect(state.mode == .mini)
        let restoredMode2 = state.restoreRequested()
        #expect(restoredMode2 == nil)
        let acceptedMode1 = state.setMode(.fullscreen)
        #expect(acceptedMode1)
    }

    @Test("A late expansion tap and repeated willStart cannot replace the PiP origin")
    func frozenOrigin() {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        let acceptedMode2 = state.setMode(.fullscreen)
        #expect(!acceptedMode2)
        state.willStartPiP()
        state.didStartPiP()
        let restoredMode3 = state.restoreRequested()
        #expect(restoredMode3 == .mini)
        let restoredMode4 = state.restoreRequested()
        #expect(restoredMode4 == .mini)
    }

    @Test("PiP failure rolls back readiness without losing the current placement")
    func failureAllowsAnotherAttempt() {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        state.failedToStartPiP()
        #expect(state.mode == .mini)
        #expect(state.returnMode == nil)
        #expect(state.pipPhase == .inactive)
        let acceptedMode3 = state.setMode(.fullscreen)
        #expect(acceptedMode3)
        state.willStartPiP()
        state.didStartPiP()
        let restoredMode5 = state.restoreRequested()
        #expect(restoredMode5 == .fullscreen)
    }

    @Test("End during every PiP phase rejects subsequent restoration", arguments: [0, 1, 2])
    func terminalSessionCannotRestore(phase: Int) {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        if phase > 0 { state.didStartPiP() }
        if phase > 1 { _ = state.restoreRequested() }
        state.end()
        #expect(state.pipPhase == .stopping)
        let restoredMode6 = state.restoreRequested()
        #expect(restoredMode6 == nil)
        state.didStartPiP()
        let acceptedMode4 = state.setMode(.fullscreen)
        #expect(!acceptedMode4)
        state.didStopPiP()
        state.willStartPiP()
        #expect(state.isEnded)
        #expect(state.returnMode == nil)
        #expect(state.pipPhase == .inactive)
        let restoredMode7 = state.restoreRequested()
        #expect(restoredMode7 == nil)
    }

    @Test("Replacement starts fresh after a session ended in mini-player PiP")
    func replacementDropsPriorPlacement() {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        state.end()
        state.begin()
        #expect(state == State())
        let restoredMode8 = state.restoreRequested()
        #expect(restoredMode8 == nil)
        state.willStartPiP()
        let restoredMode9 = state.restoreRequested()
        #expect(restoredMode9 == .fullscreen)
    }

    @Test("Duplicate stop and failure callbacks cannot undo terminal teardown")
    func cleanupIsIdempotent() {
        var state = State()
        state.willStartPiP()
        state.end()
        state.didStopPiP()
        state.didStopPiP()
        state.failedToStartPiP()
        #expect(state.isEnded)
        let restoredMode10 = state.restoreRequested()
        #expect(restoredMode10 == nil)
        let acceptedMode5 = state.setMode(.mini)
        #expect(!acceptedMode5)
    }

    @Test("Repeated PiP sessions capture the latest in-app placement")
    func latestPlacementWinsNextTrip() {
        var state = State()
        for mode in [State.Mode.mini, .fullscreen, .mini] {
            let acceptedMode6 = state.setMode(mode)
            #expect(acceptedMode6)
            state.willStartPiP()
            state.didStartPiP()
            let restoredMode11 = state.restoreRequested()
            #expect(restoredMode11 == mode)
            state.didStopPiP()
        }
    }

    @Test("Actual foreground activation requests PiP return once in both placements",
          arguments: [State.Mode.fullscreen, .mini])
    func foregroundReturnsOnce(mode: State.Mode) {
        var state = State()
        state.setMode(mode)
        state.willStartPiP()
        state.didStartPiP()
        let first = state.inlineReturnOnActivation()
        let duplicate = state.inlineReturnOnActivation()
        let pending = state.pendingInlineReturnOnStart()
        #expect(first)
        #expect(!duplicate)
        #expect(!pending)
        #expect(state.mode == mode)
        #expect(state.returnMode == mode)
        #expect(state.pipPhase == .active)
    }

    @Test("Activation during PiP startup waits for didStart and is consumed once")
    func activationDuringStartup() {
        var state = State()
        state.setMode(.mini)
        state.willStartPiP()
        let activation = state.inlineReturnOnActivation()
        let premature = state.pendingInlineReturnOnStart()
        #expect(!activation)
        #expect(!premature)
        state.didStartPiP()
        let deferred = state.pendingInlineReturnOnStart()
        let duplicate = state.pendingInlineReturnOnStart()
        let laterActivation = state.inlineReturnOnActivation()
        #expect(deferred)
        #expect(!duplicate)
        #expect(!laterActivation)
        #expect(state.mode == .mini)
    }

    @Test("Initial PiP start does not infer a return from a scene still being foreground")
    func initialStartDoesNotStopPiP() {
        var state = State()
        let earlierActivation = state.inlineReturnOnActivation()
        state.willStartPiP()
        state.didStartPiP()
        let didStart = state.pendingInlineReturnOnStart()
        #expect(!earlierActivation)
        #expect(!didStart)
        #expect(state.pipPhase == .active)
    }

    @Test("An AVKit restoration already in progress needs no extra stop request")
    func existingRestoreDoesNotStopTwice() {
        var state = State()
        state.willStartPiP()
        _ = state.inlineReturnOnActivation()
        state.didStartPiP()
        _ = state.restoreRequested()
        let activation = state.inlineReturnOnActivation()
        let deferred = state.pendingInlineReturnOnStart()
        #expect(!activation)
        #expect(!deferred)
        #expect(state.pipPhase == .restoring)
    }

    @Test("Closing or ending PiP cannot turn a pending activation into reopening")
    func closingDiscardsPendingActivation() {
        for endsSession in [false, true] {
            var state = State()
            state.willStartPiP()
            _ = state.inlineReturnOnActivation()
            if endsSession { state.end() }
            state.didStopPiP()
            state.didStartPiP()
            let activation = state.inlineReturnOnActivation()
            let deferred = state.pendingInlineReturnOnStart()
            let restored = state.restoreRequested()
            #expect(!activation)
            #expect(!deferred)
            #expect(restored == nil)
            #expect(state.isEnded == endsSession)
        }
    }

    @Test("Every new PiP cycle gets a fresh foreground-return request after stop or failure")
    func returnRequestResetsPerCycle() {
        var state = State()
        for fails in [false, true, false] {
            state.willStartPiP()
            state.didStartPiP()
            let request = state.inlineReturnOnActivation()
            #expect(request)
            if fails { state.failedToStartPiP() } else { state.didStopPiP() }
        }
        state.willStartPiP()
        _ = state.inlineReturnOnActivation()
        state.end()
        state.begin()
        state.willStartPiP()
        state.didStartPiP()
        let noStalePending = state.pendingInlineReturnOnStart()
        let fresh = state.inlineReturnOnActivation()
        #expect(!noStalePending)
        #expect(fresh)
    }

    @Test("A failed startup discards the activation queued for that PiP attempt")
    func failedStartupDiscardsQueuedReturn() {
        var state = State()
        state.willStartPiP()
        _ = state.inlineReturnOnActivation()
        state.failedToStartPiP()
        state.willStartPiP()
        state.didStartPiP()
        let stale = state.pendingInlineReturnOnStart()
        let fresh = state.inlineReturnOnActivation()
        #expect(!stale)
        #expect(fresh)
    }
}
