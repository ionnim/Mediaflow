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

    /// Position in Jellyfin ticks from playbackTime (survives player.stop(),
    /// unlike player.currentTime). Falls back to resumePositionTicks only when
    /// playbackTime == 0; NOT max(ticks, resumePositionTicks), which clamped a
    /// rewind past the resume point back up so Jellyfin never recorded it.
    var currentPositionTicks: Int64 {
        let ticks = Int64(playbackTime * 10_000_000)
        return ticks > 0 ? ticks : resumePositionTicks
    }

    /// The playhead sits where the episode is over as far as the viewer is concerned: at or past the
    /// outro marker, or inside the no-marker end window. Live has no end to reach.
    var hasReachedEndOfContent: Bool {
        guard !isLiveSession, hasStartedPlaying else { return false }
        return NextEpisodePolicy.isInsideTriggerWindow(
            outroStartSeconds: outroSegment?.startSeconds,
            sourceTime: player.sourceTime,
            remainingSeconds: effectiveDuration > 0 ? effectiveDuration - playbackTime : .infinity
        )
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
    func reportProgress(whileHeld: Bool = false, allowsZero: Bool = false) async {
        #if DEBUG && os(iOS)
        if hapticSceneRun != nil { return }
        #endif
        // The item is the movie while a pre-roll plays, and nothing about the movie happened yet.
        guard !isPlayingPreroll else { return }
        let isLibraryChannel = libraryChannel != nil
        if isLibraryChannel, !hasReportedStart || isTearingDown || Task.isCancelled { return }
        guard whileHeld || !progressReportsHeldForSuspension || isPlaying else { return }
        let ticks = currentPositionTicks
        guard isLibraryChannel || ticks > 0 || allowsZero else { return }
        if !isLibraryChannel {
            recordLocalProgress(positionTicks: ticks, played: false, allowsZero: allowsZero)
        }
        let report = PlaybackProgressReport(
            itemId: isLibraryChannel ? nil : item.id,
            mediaSourceId: mediaSourceID,
            playSessionId: playSessionID,
            positionTicks: ticks,
            isPaused: !isPlaying,
            canSeek: !isLibraryChannel,
            playMethod: activePlayMethod,
            audioStreamIndex: nil,
            subtitleStreamIndex: nil,
            sessionItem: isLibraryChannel ? PlaybackSessionItem(item) : nil
        )
        let service = playbackService
        let send: @Sendable () async -> Void = {
            do {
                try await service.reportPlaybackProgress(report)
            } catch {
                #if DEBUG
                print("[SessionReport] Progress FAILED: \(type(of: error))")
                #endif
            }
        }
        if isLibraryChannel { await Self.enqueueLibraryChannelReport(service: service, userID: userID, send).value }
        else { await send() }
    }

    /// Sends one stop report and tells the rest of the app about it. Every session close ends here
    /// (audit PCORE-R201), so the notification shape and the shelf refresh cannot drift again.
    @MainActor static func deliverStop(
        _ report: PlaybackStopReport, seriesID: String?, serverID: String?,
        service: JellyfinPlaybackServiceProtocol, userID: String? = nil, refreshesShelf: Bool = true
    ) async {
        do {
            try await service.reportPlaybackStopped(report)
            guard let itemID = report.itemId else { return }
            // Payload lets detail/Home patch this item's resume position in
            // place, race-free, instead of re-fetching (issue #24). The series and server ids let Home
            // bring a hidden show back and name the right server on a combined Home.
            var userInfo: [String: Any] = [
                PlaybackProgressKey.itemID: itemID,
                PlaybackProgressKey.positionTicks: report.positionTicks
            ]
            userInfo[PlaybackProgressKey.seriesID] = seriesID
            userInfo[PlaybackProgressKey.serverID] = serverID
            userInfo[PlaybackProgressKey.userID] = userID
            NotificationCenter.default.post(name: .playbackProgressDidChange, object: nil, userInfo: userInfo)
            // Inside the do: a failed report means the server never learned the new
            // position, so the shelf has nothing new to fetch.
            // Not at an auto-advance seam: Home defers its reload there on purpose (#12).
            if refreshesShelf { TopShelfRefresher.invalidate() }
        } catch {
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
