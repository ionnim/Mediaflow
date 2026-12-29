import Foundation

enum NeutralLevel {
    /// Resume-progress track. Opaque, and neither a material nor a translucent black. Both of those
    /// let the artwork through, so on a bright still the track ends up as light as the fill and the
    /// played part stops being readable: measured on a bright backdrop, white-at-30% put fill and
    /// track at 183 vs 115 luma (1.54:1), while this level puts them at 183 vs 44 (3.46:1).
    nonisolated static let resumeTrack = 0.13
}
