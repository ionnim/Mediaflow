import ActivityKit
import AppIntents
import Foundation

nonisolated struct DownloadActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        enum Status: String, Codable, Sendable { case downloading, complete, stopped }

        let subtitle: String
        let progress: Double
        let status: Status

        var symbol: String {
            switch status {
            case .downloading: "arrow.down.circle.fill"
            case .complete: "checkmark.circle.fill"
            case .stopped: "pause.circle.fill"
            }
        }
    }

    static let downloadsURL = URL(string: "mediaflow://downloads")!

    let batchID: UUID
    let title: String
    let pauseTitle: String
}

struct PauseDownloadActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause downloads"
    static let isDiscoverable = false
    @MainActor static var onPause: ((UUID) async -> Void)?

    @Parameter(title: "Download batch") var batchID: String

    init() {}

    init(batchID: UUID) {
        self.batchID = batchID.uuidString
    }

    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: batchID) { await Self.pause(id) }
        return .result()
    }

    @MainActor private static func pause(_ id: UUID) async {
        await onPause?(id)
    }
}
