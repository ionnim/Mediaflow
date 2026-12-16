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

    /// Drag from the current volume, regardless of where the finger landed on the track.
    static let volumeDragThreshold: CGFloat = 6

    static func sliderVolume(from start: Float, translation: CGSize, width: CGFloat, dragging: Bool) -> Float? {
        guard width > 0, dragging || (abs(translation.width) >= volumeDragThreshold
            && abs(translation.width) > abs(translation.height)) else { return nil }
        return min(1, max(0, start + Float(translation.width / width)))
    }
}
