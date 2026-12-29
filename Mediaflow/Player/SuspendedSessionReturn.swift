import Foundation

/// upstream #184: what a VOD session does when the app comes back from a suspension that tore its
/// pipeline down (a sleeping Apple TV, a television switched off, Home and a long stay elsewhere).
///
/// The player used to come back on the frame it left and reload there, whatever had happened in
/// between. Its next progress tick and its stop report then wrote that old position over whatever the
/// server had learned meanwhile: an episode finished on a second Apple TV went back to unwatched at
/// yesterday's position and reappeared in Continue Watching.
///
/// While the session is suspended it says nothing to the server (`progressReportsHeldForSuspension`),
/// and on the way back it asks the server first. A session the server moved past closes without a
/// stop report. One that was away long enough closes too, so a television switched on the next day
/// does not open on a paused frame nobody remembers, and reports where it stood only if the server
/// still agrees. Everything else reloads in place as before.
enum SuspendedSessionReturn: Equatable {
    case reload
    case close(reportsStop: Bool)

    var logLabel: String {
        switch self {
        case .reload: "reloading in place"
        case .close(let reportsStop): reportsStop ? "closing with a stop report" : "closing without a stop report"
        }
    }

    /// Only consulted on a real background return that needs a fresh playback pipeline.
    static let closeAfterSeconds: TimeInterval = 60 * 60

    /// Allow for in-flight position reports at suspension and clock skew.
    static let serverActivitySlack: TimeInterval = 60

    /// The progress timer reports every 10 s, so a server that heard a tick before the pause and not
    /// the pause itself is off by up to that much without anybody else having played anything.
    static let positionToleranceTicks: Int64 = 15 * 10_000_000

    static func decide(awaySeconds: TimeInterval, serverMovedOn: Bool?) -> SuspendedSessionReturn {
        if serverMovedOn == true { return .close(reportsStop: false) }
        guard awaySeconds >= closeAfterSeconds else { return .reload }
        // An unanswered check closes without a report: the position went out on the way in, and a
        // stop report that might be stale is the bug this exists for.
        return .close(reportsStop: serverMovedOn == false)
    }

    /// Whether another client played this item after the session was suspended.
    ///
    /// A start on any client stamps `LastPlayedDate`, so a newer stamp says someone was here. It does
    /// not say they moved anything, hence the second half: a finish clears the position and sets
    /// `Played`, a partial watch leaves a different position. Without a readable stamp nothing is
    /// known, and the session behaves as it did before.
    static func serverMovedOn(server: UserItemData, suspendedAt: Date, positionTicks: Int64) -> Bool {
        guard let lastPlayed = JellyfinDate.parse(server.lastPlayedDate),
              lastPlayed > suspendedAt.addingTimeInterval(serverActivitySlack) else { return false }
        if server.played == true { return true }
        return abs((server.playbackPositionTicks ?? 0) - positionTicks) > positionToleranceTicks
    }

    /// Whether a stop report may go out while the hold is up (audit PHOST-201). The hold keeps a
    /// SUSPENDED session quiet, one that is not playing and may hold a stale position. A session that
    /// kept playing through the background (PiP, background audio), or played or ended after the hold
    /// began, is the newest writer: without its stop a finished title is never marked watched. Both
    /// terms need a live pipeline at stop time, so a session that was paused and torn down since stays
    /// quiet (R2-SESSION-CLOSE-2).
    static func stopMayReport(held: Bool, isPlaying: Bool, playedSinceHold: Bool, backendRunning: Bool) -> Bool {
        !held || (backendRunning && (isPlaying || playedSinceHold))
    }

    /// Whether an engine state emission during the hold counts as "this session played". A torn-down
    /// session (no backend) or one still waiting for its background reload can flip to `.playing` on a
    /// Play press without any pipeline behind it, and that must not lift the hold (R-SESSION-CLOSE-1).
    static func latchesPlayed(held: Bool, backendRunning: Bool, awaitingReload: Bool) -> Bool {
        held && backendRunning && !awaitingReload
    }
}

/// A pause holds a server snapshot for this running player only. It never becomes
/// a second resume store. A later stop, even without a Play press, checks it too.
@MainActor
final class PlaybackPause {
    let store: StreamingProgressStore
    let key: StreamingProgressStore.Key
    let ticks: Int64
    let started: Date
    var baseline: UserItemData?
    var detected: UserItemData?

    init(store: StreamingProgressStore, profile: ProfileKey, itemID: String, ticks: Int64, started: Date = Date()) {
        self.store = store
        self.key = .init(profile: profile, itemID: itemID)
        self.ticks = ticks
        self.started = started
    }

    /// Compare server snapshots, not the magnitude of the playhead. A new play
    /// date alone can be a second client simply opening the same frame.
    func differs(_ data: UserItemData) -> Bool {
        let stamp = JellyfinDate.parse(data.lastPlayedDate)
        if let baseline {
            if let before = JellyfinDate.parse(baseline.lastPlayedDate), let stamp, stamp < before { return false }
            if (data.played == true) != (baseline.played == true) { return true }
            let old = max(0, baseline.playbackPositionTicks ?? 0)
            let new = max(0, data.playbackPositionTicks ?? 0)
            if old > 0 && new == 0 { return true }
            // The baseline was fetched *after* our final heartbeat. Ignore subsecond rounding.
            return abs(new - old) >= 10_000_000
        }
        // No baseline after an outage. Only positive evidence of later activity
        // can distinguish a remote edit from the previous successful heartbeat.
        guard let stamp, stamp > started else { return false }
        return data.played == true || abs(max(0, data.playbackPositionTicks ?? 0) - ticks) > SuspendedSessionReturn.positionToleranceTicks
    }

    func capture() async {
        guard let server = await store.userData(for: key), !Task.isCancelled else { return }
        if differs(server) { detected = server }
        else { baseline = server }
    }

    func check() async -> UserItemData? {
        guard let server = await store.userData(for: key), !Task.isCancelled else { return detected }
        detected = differs(server) ? server : nil
        return detected
    }

    func permitsStop() async -> Bool {
        guard detected == nil, let server = await store.userData(for: key), !Task.isCancelled else { return false }
        return !differs(server)
    }
}

struct PlaybackConflict: Equatable {
    let localTicks: Int64
    let server: UserItemData
    var remoteTicks: Int64 { max(0, server.playbackPositionTicks ?? 0) }
    var finished: Bool { server.played == true && remoteTicks == 0 }
}

import SwiftUI

struct PlaybackConflictPrompt: ViewModifier {
    let model: PlayerViewModel
    let dismiss: () -> Void

    func body(content: Content) -> some View {
        content.alert("player.conflict.title", isPresented: Binding(
            get: { model.playbackConflict != nil },
            set: { if !$0 { model.playbackConflict = nil } }
        ), presenting: model.playbackConflict) { conflict in
            if conflict.finished {
                Button("player.conflict.keepFinished") { dismiss() }
            } else {
                let position = model.formatSeconds(Double(conflict.remoteTicks) / 10_000_000)
                Button("player.conflict.remote \(position)") { model.resolvePlaybackConflict(conflict, useServer: true) }
            }
            let local = model.formatSeconds(Double(conflict.localTicks) / 10_000_000)
            Button("player.conflict.local \(local)") { model.resolvePlaybackConflict(conflict, useServer: false) }
            Button("common.cancel", role: .cancel) {}
        } message: { conflict in
            if conflict.finished {
                Text("player.conflict.finished")
            } else {
                Text("player.conflict.changed")
            }
        }
    }
}
