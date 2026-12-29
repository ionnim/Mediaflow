import CoreGraphics

/// Maps touches in the video area to playback and level adjustments.
enum PlayerTouchInput {
    /// Preferences specify the interval independently for each half.
    static func skipDirection(forTapX x: CGFloat, width: CGFloat) -> Int? {
        guard width > 0 else { return nil }
        return x < width / 2 ? -1 : 1
    }

    static func pictureMode(forPinchScale scale: CGFloat) -> PlaybackPreferences.PictureMode? {
        guard scale.isFinite, scale > 0 else { return nil }
        if scale >= 1.08 { return .fill }
        if scale <= 1 / 1.08 { return .original }
        return nil
    }

    /// Upward drag raises the level. Returned delta is a 0...1-scaled fraction of the drag height.
    static func levelDelta(translationY: CGFloat, height: CGFloat) -> Double {
        guard height > 0 else { return 0 }
        return Double(-translationY / height)
    }

    /// Both sliders move relative to their initial value, regardless of where the finger landed.
    static let sliderDragThreshold: CGFloat = 6

    /// The frame shows the relative seek target, but follows the finger even when
    /// the viewer picked up the rail far away from the playhead.
    static func previewFrame(rail: CGRect, fingerX: CGFloat, aspect: CGFloat,
                             pad: Bool, landscape: Bool, inlineClocks: Bool) -> CGRect {
        let height: CGFloat = pad ? (landscape ? 154 : 172) : (landscape ? 104 : 124)
        let bottom = rail.minY - (inlineClocks ? 12 : 36)
        guard aspect.isFinite, aspect > 0, rail.width > 0, bottom > 56 else { return .zero }
        let width = min(rail.width, height * 16 / 9, min(height, bottom - 56) * aspect)
        let x = min(max(fingerX - width / 2, rail.minX), rail.maxX - width)
        return CGRect(x: x, y: bottom - width / aspect, width: width, height: width / aspect)
    }

    static func sliderFraction(from start: Float, translation: CGSize, width: CGFloat, dragging: Bool) -> Float? {
        guard width.isFinite, width > 0, translation.width.isFinite,
              dragging || (abs(translation.width) >= sliderDragThreshold
            && abs(translation.width) > abs(translation.height)) else { return nil }
        return min(1, max(0, start + Float(translation.width / width)))
    }
}

/// Keep the playhead and the rail width fixed for one touch. Both may change while
/// the player clock advances or the time label alongside the rail changes length.
@MainActor
struct PlayerTimelineDrag {
    private var anchor: (progress: Float, width: CGFloat)?
    private var dragging = false

    mutating func update(_ model: PlayerViewModel, translation: CGSize, width: CGFloat) {
        guard model.scrubReferenceDuration > 0, !model.isLoading else { return }
        if anchor == nil {
            guard width.isFinite, width > 0 else { return }
            anchor = (model.isLiveSession ? model.liveDisplayedProgress : model.displayedProgress, width)
            model.cancelControlsHide()
        }
        guard let anchor, let fraction = PlayerTouchInput.sliderFraction(
            from: anchor.progress, translation: translation, width: anchor.width, dragging: dragging
        ) else { return }
        dragging = true
        model.scrub(toFraction: model.isLiveSession ? max(model.liveRail.availableFrom, fraction) : fraction)
    }

    mutating func finish(_ model: PlayerViewModel, commit: Bool) {
        guard anchor != nil else { return }
        defer { self = PlayerTimelineDrag() }
        guard dragging, model.isScrubbing else {
            model.scheduleControlsHide()
            return
        }
        if commit && !model.isLoading && model.scrubReferenceDuration > 0 {
            model.commitScrub()
        } else {
            model.cancelScrub()
        }
    }
}
