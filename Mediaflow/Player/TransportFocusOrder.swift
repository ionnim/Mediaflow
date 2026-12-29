import AetherEngine
import Foundation

extension PlayerViewModel {
    var showsMusicRecognitionButton: Bool {
        !isPlayingPreroll && !isLiveSession && preferences.playerControls.isVisible(.musicRecognition, in: .transport)
    }

    var showsDetailsButton: Bool {
        !isPlayingPreroll && preferences.playerControls.isVisible(.details, in: .transport)
    }

    #if !os(macOS)
    var canShowSkipButtons: Bool {
        libraryPlayback == nil && scrubReferenceDuration > 0
    }

    /// The touch overlay and Siri Remote use the same row, including when a live DVR window disappears.
    var centerControlOrder: [ControlsFocus] {
        canShowSkipButtons ? [.skipBackwardButton, .playPauseButton, .skipForwardButton] : [.playPauseButton]
    }
    #endif

    /// Where one left or right press moves focus along a transport row. A focus that is no longer in the
    /// row (the skip segment ended, a chip vanished after a retune) re-seats on the row start; the
    /// press that finds it so is spent on that (upstream #103, audit PUI-206). nil at either end.
    static func steppedTransportFocus(order: [ControlsFocus], current: ControlsFocus, direction: Int) -> ControlsFocus? {
        guard let index = order.firstIndex(of: current) else { return order.first }
        let next = index + direction
        return order.indices.contains(next) ? order[next] : nil
    }

    /// Left-to-right order of the VOD transport buttons. Built from the same gates TransportBar
    /// renders with: the bar draws exactly this list, else left/right focus lands on an unrendered
    /// button. Live has its own row (LiveTransportBar) and does not use this.
    ///
    /// `controls` is the viewer's arrangement (upstream #194). The two prompts lead, ahead of it: they
    /// are not in the list, and Up from the scrub bar is meant to find them first.
    static func transportFocusOrder(
        controls: [PlayerControl],
        hasSkippableSegment: Bool,
        hasNextEpisodePrompt: Bool,
        episodeCount: Int,
        chapterCount: Int,
        hasAudioTracks: Bool,
        hasSubtitles: Bool,
        hasQualityChoice: Bool,
        offersUpscaleToggle: Bool = false,
        isPiPAvailable: Bool
    ) -> [ControlsFocus] {
        var order: [ControlsFocus] = []
        if hasSkippableSegment { order.append(.skipSegmentButton) }
        // Next to the skip button on purpose: both are "press once to move forward", and the two
        // trade places across an episode seam (upstream #103).
        if hasNextEpisodePrompt { order.append(.nextEpisodeButton) }
        for control in controls {
            switch control {
            case .restart: order.append(.restartButton)
            case .episodes where episodeCount > 1: order.append(.episodeButton)
            case .chapters where chapterCount > 1: order.append(.chapterButton)
            case .audio where hasAudioTracks: order.append(.audioButton)
            case .subtitles where hasSubtitles: order.append(.subtitleButton)
            case .quality where hasQualityChoice: order.append(.qualityButton)
            case .speed: order.append(.speedButton)
            case .picture: order.append(.pictureButton)
            case .upscaling where offersUpscaleToggle: order.append(.upscaleButton)
            case .pip where isPiPAvailable: order.append(.pipButton)
            case .stats: order.append(.infoButton)
            default: break
            }
        }
        return order
    }

    /// Left-to-right order of the LIVE transport controls (LiveTransportBar). Same contract as the
    /// VOD order above: the bar renders this list, so the two cannot drift. Return to Live is the
    /// live prompt and leads, outside the viewer's arrangement.
    static func liveTransportFocusOrder(
        controls: [PlayerControl],
        isAtLiveEdge: Bool,
        hasAudioTracks: Bool,
        hasSubtitles: Bool,
        offersUpscaleToggle: Bool = false,
        isPiPAvailable: Bool,
        offersMultiview: Bool,
        offersDetails: Bool = false
    ) -> [ControlsFocus] {
        var order: [ControlsFocus] = []
        // Return to Live exists only while behind the edge; at the edge there is nothing to return to.
        if !isAtLiveEdge { order.append(.returnToLiveButton) }
        #if os(tvOS)
        if offersDetails { order.append(.detailsButton) }
        #endif
        for control in controls {
            switch control {
            case .audio where hasAudioTracks: order.append(.audioButton)
            case .subtitles where hasSubtitles: order.append(.subtitleButton)
            case .picture: order.append(.pictureButton)
            case .upscaling where offersUpscaleToggle: order.append(.upscaleButton)
            case .pip where isPiPAvailable: order.append(.pipButton)
            case .multiview where offersMultiview: order.append(.multiviewButton)
            case .stats: order.append(.infoButton)
            default: break
            }
        }
        return order
    }

    /// Time-sensitive prompts take precedence over permanent controls such as Details.
    /// Otherwise avoid landing on Restart if there is another target.
    static func upLanding(in order: [ControlsFocus]) -> ControlsFocus? {
        order.first(where: { $0 == .skipSegmentButton || $0 == .nextEpisodeButton })
            ?? order.first(where: { $0 != .restartButton }) ?? order.first
    }

    /// The VOD order for the current session, gated exactly as TransportBar renders. Reading the
    /// order instead of restating its gates is what keeps focus off a button that is not there.
    var transportFocusOrder: [ControlsFocus] {
        #if os(tvOS)
        if isPlayingPreroll { return [] }
        #endif
        let controls = preferences.playerControls.visibleControls(in: .transport)
        let order = Self.transportFocusOrder(
            controls: controls,
            hasSkippableSegment: activeSkipSegment != nil,
            hasNextEpisodePrompt: showNextEpisodeOverlay && nextEpisode != nil,
            episodeCount: seasonEpisodes.count,
            chapterCount: chapters.count,
            hasAudioTracks: !player.audioTracks.isEmpty,
            hasSubtitles: !subtitleStreams.isEmpty || supportsSubtitleSearch,
            hasQualityChoice: supportsQualityChoice,
            offersUpscaleToggle: upscaleToggleState != nil,
            isPiPAvailable: isPiPAvailable)
        #if os(tvOS)
        let leading: [ControlsFocus] = controls.compactMap {
            switch $0 {
            case .details where showsDetailsButton: .detailsButton
            case .musicRecognition where showsMusicRecognitionButton: .musicButton
            default: nil
            }
        }
        let shareable = !isLiveSession && libraryChannel == nil && !item.isVirtual &&
            (item.type == .movie || item.seriesId.flatMap { SharedTitleLink.Episode(item: item, seriesID: $0) } != nil)
        return leading + order + (shareable ? [.shareMomentButton] : [])
        #else
        return order
        #endif
    }

    /// The live order for the current session, gated exactly as LiveTransportBar renders.
    var liveTransportFocusOrder: [ControlsFocus] {
        Self.liveTransportFocusOrder(
            controls: preferences.playerControls.visibleControls(in: .live),
            isAtLiveEdge: isAtLiveEdge,
            hasAudioTracks: !displayAudioTracks.isEmpty,
            hasSubtitles: !displaySubtitleStreams.isEmpty,
            offersUpscaleToggle: upscaleToggleState != nil,
            isPiPAvailable: isPiPAvailable,
            offersMultiview: offersMultiview,
            offersDetails: showsDetailsButton)
    }
}
