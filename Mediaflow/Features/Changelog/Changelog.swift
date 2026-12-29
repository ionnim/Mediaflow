import Foundation

/// User-facing release notes, newest-first; add each new entry at the top of `entries`.
/// WhatsNewView fires once on first launch after update; group highlights by kind (.new / .improve / .fix).
enum Changelog {
    #if os(macOS)
    private static let recommendations: LocalizedStringResource = "firstRun.recommendations.mac.subtitle"
    #else
    private static let recommendations: LocalizedStringResource = "firstRun.recommendations.subtitle"
    #endif

    static let entries: [ChangelogEntry] = [
        // MARK: Mediaflow 0.9.1
        ChangelogEntry(
            version: "0.9.1",
            highlights: [
                ChangelogHighlight(
                    .new, "changelog.0_9_1.widgets.title", "changelog.0_9_1.widgets.body", icon: "square.grid.2x2"
                ),
                ChangelogHighlight(
                    .improve, "changelog.0_9_1.spotlight.title", "changelog.0_9_1.spotlight.body", icon: "magnifyingglass"
                ),
                ChangelogHighlight(
                    .new, "changelog.0_9_1.map.title", "changelog.0_9_1.map.body", icon: "map"
                ),
                ChangelogHighlight(
                    .new, .init("Mediaflow Optimizer", table: "Administration"),
                    .init("optimizer.release.scope", table: "Administration"),
                    icon: "magnifyingglass.circle"
                ),
                ChangelogHighlight(
                    .improve, .init("Resume now", table: "Administration"),
                    .init("optimizer.release.resume", table: "Administration"),
                    icon: "play.circle"
                ),
            ]
        ),
        // MARK: Mediaflow 0.9.0
        ChangelogEntry(
            version: "0.9.0",
            highlights: [
                ChangelogHighlight(
                    .new, "firstRun.recommendations.title", recommendations, icon: "film"
                ),
                ChangelogHighlight(
                    .new, "firstRun.channels.title", "firstRun.channels.subtitle",
                    icon: "tv"
                ),
                ChangelogHighlight(
                    .new, "firstRun.reviews.title", "firstRun.reviews.subtitle",
                    icon: "bubble.left.and.bubble.right"
                ),
            ]
        ),
    ]

    /// Newest release, used by WhatsNewView and the version-tracking preference.
    static var latest: ChangelogEntry? {
        entries.first
    }
}
