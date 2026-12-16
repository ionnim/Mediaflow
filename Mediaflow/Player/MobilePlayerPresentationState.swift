/// Placement of one mobile playback session. This contains no playback position or transport intent:
/// both continue to belong to the existing player throughout full-screen, mini-player and PiP moves.
/// Kept independent of UIKit so its lifecycle can also be exercised by the existing test target.
struct MobilePlayerPresentationState: Equatable {
    enum Mode: Equatable { case fullscreen, mini }
    enum PiPPhase: Equatable { case inactive, starting, active, restoring, stopping }

    private(set) var mode: Mode = .fullscreen
    private(set) var pipPhase: PiPPhase = .inactive
    private(set) var returnMode: Mode?
    private(set) var isEnded = false
    private var wantsInlineReturn = false
    private var inlineReturnIssued = false

    /// A new session starts with no PiP history. The owner must reject callbacks from older sessions
    /// by identity before forwarding them here.
    mutating func begin(mode: Mode = .fullscreen) {
        self = Self()
        self.mode = mode
    }

    /// A placement move must finish before PiP captures its origin. Ignore input while AVKit owns
    /// the transition, rather than letting a late tap overwrite the remembered return placement.
    @discardableResult
    mutating func setMode(_ mode: Mode) -> Bool {
        guard !isEnded, pipPhase == .inactive else { return false }
        self.mode = mode
        return true
    }

    mutating func willStartPiP() {
        guard !isEnded, pipPhase == .inactive else { return }
        returnMode = mode
        resetInlineReturn()
        pipPhase = .starting
    }

    mutating func didStartPiP() {
        guard !isEnded, pipPhase == .starting else { return }
        pipPhase = .active
    }

    /// Called for an actual activation of the session's source scene. Request stopping system PiP
    /// once so its picture returns to the already-mounted app placement, without changing transport.
    /// Activation may arrive while AVKit is still starting; defer that request until didStart.
    mutating func inlineReturnOnActivation() -> Bool {
        guard !isEnded else { return false }
        switch pipPhase {
        case .starting:
            wantsInlineReturn = true
            return false
        case .active:
            guard !inlineReturnIssued else { return false }
            wantsInlineReturn = false
            inlineReturnIssued = true
            return true
        case .inactive, .restoring, .stopping:
            return false
        }
    }

    /// didStart alone is not evidence of a return: an initial swipe-Home transition may still report
    /// a foreground scene. Only consume an activation explicitly observed during `.starting`.
    mutating func pendingInlineReturnOnStart() -> Bool {
        guard !isEnded, pipPhase == .active, wantsInlineReturn, !inlineReturnIssued else { return false }
        wantsInlineReturn = false
        inlineReturnIssued = true
        return true
    }

    /// A request for layout readiness, not proof that the user tapped Return: native AVKit can also
    /// call its restoration delegate for a close or EOF. The owner must not activate the app or
    /// create a player from this value, and answers the completion only after validating its host.
    mutating func restoreRequested() -> Mode? {
        guard !isEnded,
              pipPhase == .starting || pipPhase == .active || pipPhase == .restoring,
              let returnMode else { return nil }
        pipPhase = .restoring
        return returnMode
    }

    /// Stopping PiP alone neither opens the player nor ends playback. AVKit supplies no stop reason;
    /// explicit session teardown and natural end reach `end()` separately.
    mutating func didStopPiP() {
        pipPhase = .inactive
        returnMode = nil
        resetInlineReturn()
    }

    mutating func failedToStartPiP() {
        pipPhase = .inactive
        returnMode = nil
        resetInlineReturn()
    }

    /// Mark terminal before asking AVKit to stop, so a synchronous/late restore cannot revive it.
    mutating func end() {
        isEnded = true
        returnMode = nil
        resetInlineReturn()
        if pipPhase != .inactive { pipPhase = .stopping }
    }

    private mutating func resetInlineReturn() {
        wantsInlineReturn = false
        inlineReturnIssued = false
    }
}
