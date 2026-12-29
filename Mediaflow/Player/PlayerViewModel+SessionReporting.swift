import Foundation
import AetherEngine

extension PlayerViewModel {

    /// Jellyfin exposes one Now Playing item per device session. Its stop endpoint clears that item,
    /// so a delayed stop for a channel's previous programme must precede the next start.
    private struct ReportScope: Hashable {
        let server: URL?
        let deviceID: String
        let userID: String
        let unboundService: ObjectIdentifier?

        init(service: JellyfinPlaybackServiceProtocol, userID: String) {
            server = service.baseURL
            deviceID = service.deviceID
            self.userID = userID
            unboundService = server == nil ? ObjectIdentifier(service as AnyObject) : nil
        }
    }

    private static var pendingLibraryChannelReports: [ReportScope: (id: UUID, task: Task<Void, Never>)] = [:]

    @discardableResult
    static func enqueueLibraryChannelReport(service: JellyfinPlaybackServiceProtocol, userID: String,
                                            _ send: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let scope = ReportScope(service: service, userID: userID)
        let previous = pendingLibraryChannelReports[scope]?.task
        let identifier = UUID()
        let report = Task {
            await previous?.value
            await send()
            if pendingLibraryChannelReports[scope]?.id == identifier {
                pendingLibraryChannelReports.removeValue(forKey: scope)
            }
        }
        pendingLibraryChannelReports[scope] = (identifier, report)
        return report
    }

    /// upstream #81: every position the server would get also lands in the manifest, online or not.
    func recordLocalProgress(positionTicks: Int64, played: Bool, allowsZero: Bool = false) {
        #if DEBUG && os(iOS)
        if hapticSceneRun != nil { return }
        #endif
        guard let local = localDownload, let store = downloadStore,
              positionTicks > 0 || played || (allowsZero && positionTicks == 0),
              let current = store.item(local.id), current.directory == local.directory,
              current.manifest.downloadID == local.manifest.downloadID,
              current.manifest.createdAt == local.manifest.createdAt else { return }
        let progress = current.manifest.progress
        let position = played ? 0 : positionTicks
        let completed = progress.played || played
        // A paused heartbeat still goes to Jellyfin. Rewriting the same local position would
        // advance lastPlayed and could beat a newer watch on another device during reconciliation.
        guard progress.positionTicks != position || progress.played != completed || progress.lastPlayed == nil else { return }
        let now = Date()
        try? store.update(itemID: local.id) {
            $0.progress.positionTicks = position
            $0.progress.played = completed
            $0.progress.lastPlayed = now
            $0.progress.lastSyncedAt = nil
        }
    }

    /// Re-read before deciding whether to show pre-rolls. A Retry or a track switch already
    /// has a more precise in-session target. A deliberate restart always wins over a saved stop.
    func refreshStreamingPosition() async {
        guard let (store, profile) = streamingProgress, !isLiveSession, !isLocalSession, libraryChannel == nil,
              !startFromBeginning, resumeOverrideSeconds == nil, !hasStartedPlaying else { return }
        let generation = sessionGeneration
        let id = item.id
        guard let fresh = await store.latest(for: item, profile: profile), generation == sessionGeneration,
              item.id == id, !isTearingDown, !startFromBeginning, resumeOverrideSeconds == nil else { return }
        item.userData = fresh
    }

    typealias SavedPosition = (store: StreamingProgressStore, entry: StreamingProgressStore.Entry)

    @discardableResult
    func saveStreamingPosition(ticks: Int64, sendingReport: Bool, pause: PlaybackPause? = nil) -> SavedPosition? {
        guard playbackPause === pause else { return nil }
        guard let (store, profile) = streamingProgress, !isLiveSession, !isLocalSession,
              libraryChannel == nil, !isPlayingPreroll, !stopReportVetoed else { return nil }
        let date = lastStreamingPosition.flatMap { $0.key.itemID == item.id && $0.reportedTicks == ticks ? $0.date : nil }
        let entry = store.save(item: item, profile: profile, ticks: ticks, sendingReport: sendingReport, now: date ?? Date())
        lastStreamingPosition = entry
        return (store, entry)
    }

    /// The clock briefly reads zero while rebuilding the pipeline. Retain the last real sample,
    /// even across a rewind. Only an explicit restart or an item switch clears that sample.
    var currentPositionTicks: Int64 {
        if !isAwaitingBackgroundReload, playbackTime.isFinite, playbackTime > 0 {
            return Int64(playbackTime * 10_000_000)
        }
        return lastPlaybackTicks ?? resumePositionTicks
    }

    var hasReachedEndOfContent: Bool {
        guard !isLiveSession, !isPlayingPreroll, hasStartedPlaying else { return false }
        return player.state == .ended || PlaybackCompletionReport.isFinished(
            item: item, ticks: currentPositionTicks, outroStart: outroSegment?.startSeconds, sourceTime: player.sourceTime)
    }

    /// What a stop report should carry, given where the playhead is. See `PlaybackCompletionReport`:
    /// Jellyfin files an item as played from this number alone, and an outro marker on a show with
    /// minutes of credits sits below the line it compares against.
    var completionAwarePositionTicks: Int64 {
        PlaybackCompletionReport.positionTicks(
            playhead: currentPositionTicks,
            runtimeTicks: item.runTimeTicks,
            reachedEndOfContent: hasReachedEndOfContent
        )
    }

    func reportStart() async {
        #if DEBUG && os(iOS)
        if hapticSceneRun != nil { return }
        #endif
        guard !hasReportedStart else { return }
        let isLibraryChannel = libraryChannel != nil
        if !isLibraryChannel {
            // A viewer may leave a channel and immediately open a film in the same Jellyfin session.
            let scope = ReportScope(service: playbackService, userID: userID)
            await Self.pendingLibraryChannelReports[scope]?.task.value
        }
        guard !hasReportedStart, !Task.isCancelled, !isTearingDown else { return }
        hasReportedStart = true
        let ticks = isLibraryChannel ? resumePositionTicks : currentPositionTicks
        let report = PlaybackStartReport(
            itemId: isLibraryChannel ? nil : item.id,
            mediaSourceId: mediaSourceID,
            playSessionId: playSessionID,
            positionTicks: ticks,
            canSeek: !isLibraryChannel,
            playMethod: activePlayMethod,
            audioStreamIndex: nil,
            subtitleStreamIndex: nil,
            sessionItem: isLibraryChannel ? PlaybackSessionItem(item) : nil
        )
        let service = playbackService
        let send: @Sendable () async -> Void = {
            do {
                try await service.reportPlaybackStart(report)
            } catch {
                #if DEBUG
                print("[SessionReport] Start FAILED: \(type(of: error))")
                #endif
            }
        }
        if isLibraryChannel { await Self.enqueueLibraryChannelReport(service: service, userID: userID, send).value }
        else { await send() }
    }

    /// `whileHeld` is for the one report that belongs to the suspension itself, the position sent on
    /// the way out (`progressReportsHeldForSuspension`).
    /// `allowsZero` is for the restart, whose whole point is to move the resume point to 0.
    func reportProgress(whileHeld: Bool = false, allowsZero: Bool = false, pause: PlaybackPause? = nil) async {
        #if DEBUG && os(iOS)
        if hapticSceneRun != nil { return }
        #endif
        guard playbackPause === pause, playbackUserRoute?.isCurrent != false else { return }
        // The item is the movie while a pre-roll plays, and nothing about the movie happened yet.
        guard !isPlayingPreroll, !isTearingDown, !Task.isCancelled, !stopReportVetoed else { return }
        let isLibraryChannel = libraryChannel != nil
        if isLibraryChannel, !hasReportedStart { return }
        guard whileHeld || !progressReportsHeldForSuspension || isPlaying else { return }
        if !isLibraryChannel, !isLiveSession, !allowsZero {
            guard !isAwaitingBackgroundReload, playbackTime.isFinite, playbackTime > 0 else { return }
        }
        let ticks = allowsZero ? 0 : (pause?.ticks ?? currentPositionTicks)
        guard isLibraryChannel || ticks > 0 || allowsZero else { return }
        if !isLibraryChannel {
            recordLocalProgress(positionTicks: ticks, played: false, allowsZero: allowsZero)
        }
        let report = PlaybackProgressReport(
            itemId: isLibraryChannel ? nil : item.id,
            mediaSourceId: mediaSourceID,
            playSessionId: playSessionID,
            positionTicks: ticks,
            isPaused: pause != nil || !isPlaying,
            canSeek: !isLibraryChannel,
            playMethod: activePlayMethod,
            audioStreamIndex: nil,
            subtitleStreamIndex: nil,
            sessionItem: isLibraryChannel ? PlaybackSessionItem(item) : nil
        )
        let saved = saveStreamingPosition(ticks: ticks, sendingReport: true, pause: pause)
        let service = DependencyContainer.shared.sessionBoundReportService(for: playbackService)
        let send: @Sendable () async -> Void = {
            do {
                try await service.reportPlaybackProgress(report)
                if let saved { await saved.store.complete(saved.entry, success: true) }
            } catch {
                if let saved { await saved.store.complete(saved.entry, success: false) }
                #if DEBUG
                print("[SessionReport] Progress FAILED: \(type(of: error))")
                #endif
            }
        }
        if isLibraryChannel { await Self.enqueueLibraryChannelReport(service: service, userID: userID, send).value }
        else { await send() }
    }

    /// Send the stop report and notify observers once the position is saved.
    @MainActor static func deliverStop(
        _ report: PlaybackStopReport, seriesID: String?, serverID: String?,
        service: JellyfinPlaybackServiceProtocol, userID: String? = nil,
        saved: SavedPosition? = nil
    ) async {
        do {
            try await service.reportPlaybackStopped(report)
            if let saved, !saved.store.complete(saved.entry, success: true) { return }
            guard let itemID = report.itemId else { return }
            PlaybackProgressKey.notify(itemID: itemID, ticks: report.positionTicks, seriesID: seriesID,
                                       serverID: serverID, userID: userID)
        } catch {
            if let saved { saved.store.complete(saved.entry, success: false) }
            #if DEBUG
            print("[SessionReport] Stop FAILED: \(type(of: error))")
            #endif
        }
    }

    func startProgressReporting() {
        progressTimer?.cancel()
        progressTimer = nil
        // Every caller reaches this across an await (reportStart), and stopPlayback may have run in
        // that gap: a timer armed now would outlive the session and keep rewriting its position.
        guard !isTearingDown else { return }
        progressTimer = Task { [weak self] in
            // Wait for the first time update, then report so short views track.
            var delay: Duration = .seconds(2)
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                delay = .seconds(10)
                guard !Task.isCancelled else { return }
                // Re-resolved per tick, so the timer never keeps a dismissed view model alive.
                guard let self, !self.isTearingDown else { return }
                // A scheduled night mode switches by the hour, mid-film included (AetherEngine#923).
                self.applyAudioShaping()
                await self.reportProgress()
            }
        }
    }

    /// Report progress on pause/seek. Task handle is tracked so stopPlayback()
    /// can cancel an orphaned report after dismiss on a slow CDN.
    func reportProgressIfNeeded() {
        guard playbackPause == nil else { return }
        progressReportOnDemandTask?.cancel()
        progressReportOnDemandTask = Task { @MainActor [weak self] in
            await self?.reportProgress()
        }
    }

    func stopProgressReporting() {
        progressTimer?.cancel()
        progressTimer = nil
    }

    /// upstream #184: asks the server whether another client played this item while the session was
    /// suspended. nil when there is no answer in time: a television that just woke may not have its
    /// network back yet, and the viewer is looking at the player while this runs.
    func serverMovedOnWhileSuspended(since suspendedAt: Date, positionTicks: Int64) async -> Bool? {
        guard let service = itemService as? UserItemDataServing else { return nil }
        let itemID = item.id
        let userID = userID
        let server = await withTaskGroup(of: UserItemData?.self) { group in
            group.addTask { try? await service.userData(itemID: itemID, userID: userID) }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let server else { return nil }
        return SuspendedSessionReturn.serverMovedOn(server: server, suspendedAt: suspendedAt,
                                                    positionTicks: positionTicks)
    }
}

extension PlayerViewModel {
    /// One final pause report, then no paused heartbeats. A heartbeat every ten
    /// seconds would keep overwriting progress made on another device.
    func beginPlaybackPause() {
        guard playbackPause == nil, let (store, profile) = streamingProgress,
              hasStartedPlaying, !isTearingDown, !isPlayingPreroll, !isLiveSession, !isLocalSession,
              libraryChannel == nil, !progressReportsHeldForSuspension, !isAwaitingBackgroundReload,
              !isScrubbing, item.type == .movie || item.type == .episode else { return }
        let pause = PlaybackPause(store: store, profile: profile, itemID: item.id, ticks: currentPositionTicks)
        playbackPause = pause
        progressReportOnDemandTask?.cancel()
        let generation = sessionGeneration
        progressReportOnDemandTask = Task { [weak self] in
            guard let self, playbackPause === pause, generation == sessionGeneration else { return }
            await reportProgress(pause: pause)
            guard !Task.isCancelled, playbackPause === pause, generation == sessionGeneration else { return }
            await pause.capture()
        }
    }

    func clearPlaybackPause() {
        resumeCheck?.cancel()
        resumeCheck = nil
        playbackConflict = nil
        playbackPause = nil
    }

    /// Intercept Play from the app and from system transport. Repeated presses
    /// share a check. A cancelled alert leaves the old session read-only.
    @discardableResult
    func checkPausedPlayback() -> Bool {
        guard let pause = playbackPause else { return false }
        guard resumeCheck == nil, playbackConflict == nil, !progressReportsHeldForSuspension else { return true }
        let generation = sessionGeneration
        resumeCheck = Task { [weak self] in
            let remote = await pause.check()
            guard let self, !Task.isCancelled, playbackPause === pause, generation == sessionGeneration,
                  !isTearingDown, item.id == pause.key.itemID, streamingProgress?.profile == pause.key.profile else { return }
            resumeCheck = nil
            guard !progressReportsHeldForSuspension, playbackUserRoute?.isCurrent != false else { return }
            if let remote {
                playbackConflict = PlaybackConflict(localTicks: currentPositionTicks, server: remote)
            } else {
                resumeAfterCheck()
            }
        }
        return true
    }

    func resolvePlaybackConflict(_ conflict: PlaybackConflict, useServer: Bool) {
        guard let pause = playbackPause, pause.detected == conflict.server, !isTearingDown,
              pause.key.itemID == item.id, streamingProgress?.profile == pause.key.profile,
              playbackUserRoute?.isCurrent != false, !progressReportsHeldForSuspension else { return }
        playbackConflict = nil
        guard useServer else { resumeAfterCheck(); return }
        guard !conflict.finished else { return }
        let seconds = Double(conflict.remoteTicks) / 10_000_000
        let generation = sessionGeneration
        resumeCheck = Task { [weak self] in
            guard let self, playbackPause === pause, generation == sessionGeneration else { return }
            await player.seek(to: seconds, exact: true)
            guard !Task.isCancelled, !isTearingDown, playbackPause === pause, generation == sessionGeneration,
                  playbackUserRoute?.isCurrent != false, !progressReportsHeldForSuspension else { return }
            item.userData = conflict.server
            resumePositionTicks = conflict.remoteTicks
            lastPlaybackTicks = conflict.remoteTicks
            playbackTime = seconds
            resumeAfterCheck()
        }
    }

    private func resumeAfterCheck() {
        playbackPause = nil
        resumeCheck = nil
        resumePressPending = true
        player.play()
        showControlsTemporarily()
    }
}
