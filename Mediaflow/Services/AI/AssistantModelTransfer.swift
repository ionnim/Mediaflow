#if os(iOS) || os(tvOS)
import Foundation
import MediaflowAI

nonisolated func assistantModelSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
}

nonisolated struct AssistantModelDownloadProgress: Equatable, Sendable {
    var receivedBytes: Int64 = 0
    var bytesPerSecond: Int64?
    var sampledAt: ContinuousClock.Instant?

    func recording(receivedBytes newTotal: Int64, at now: ContinuousClock.Instant) -> Self? {
        let total = max(0, newTotal)
        guard let sampledAt, total >= receivedBytes else {
            return Self(receivedBytes: total, sampledAt: now)
        }
        let elapsed = sampledAt.duration(to: now)
        guard elapsed >= .milliseconds(500) else { return nil }
        let interval = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let rate = Int64(exactly: (Double(total - receivedBytes) / interval).rounded())
        return Self(receivedBytes: total, bytesPerSecond: rate, sampledAt: now)
    }

    func recentSpeed(at now: ContinuousClock.Instant) -> Int64? {
        guard let sampledAt, sampledAt.duration(to: now) < .seconds(4) else { return nil }
        return bytesPerSecond
    }
}

nonisolated struct AssistantTransferTag: Hashable, Sendable {
    let model: AssistantModel
    let attempt: UUID

    var value: String { "\(model.rawValue)/\(attempt.uuidString)" }

    init(model: AssistantModel, attempt: UUID = UUID()) {
        self.model = model
        self.attempt = attempt
    }

    init?(_ value: String?) {
        let parts = value?.split(separator: "/") ?? []
        guard parts.count == 2, let model = AssistantModel(rawValue: String(parts[0])),
              let attempt = UUID(uuidString: String(parts[1])) else { return nil }
        self.init(model: model, attempt: attempt)
    }

    func stagingURL(in directory: URL) -> URL {
        directory.appendingPathComponent(".\(model.rawValue)-\(attempt.uuidString).download")
    }
}

nonisolated final class AssistantModelTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let sessionID = "com.ionnim.mediaflow.assistant-models"

    enum Event: Sendable {
        case progress(AssistantTransferTag, AssistantModelDownloadProgress)
        case staged(AssistantTransferTag, URL)
        case failed(AssistantTransferTag, resume: Data?)
        case mirrorUnavailable(AssistantTransferTag)
        case backgroundEventsFinished
    }

    private let directory: URL
    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    // URLSession invokes the delegate on its serial queue.
    private var lastProgress: [Int: AssistantModelDownloadProgress] = [:]

    init(directory: URL) {
        self.directory = directory
        (events, continuation) = AsyncStream.makeStream()
        super.init()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = AssistantTransferTag(downloadTask.taskDescription) else { return }
        guard let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            continuation.yield(isMirror(downloadTask) ? .mirrorUnavailable(tag) : .failed(tag, resume: nil))
            return
        }
        // The system unlinks its temporary URL as soon as the callback returns.
        let target = tag.stagingURL(in: directory)
        do {
            try FileManager.default.moveItem(at: location, to: target)
            continuation.yield(.staged(tag, target))
        } catch {
            continuation.yield(.failed(tag, resume: nil))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let tag = AssistantTransferTag(downloadTask.taskDescription) else { return }
        let id = downloadTask.taskIdentifier
        let previous = lastProgress[id] ?? AssistantModelDownloadProgress()
        guard let progress = previous.recording(receivedBytes: totalBytesWritten, at: .now) else { return }
        lastProgress[id] = progress
        continuation.yield(.progress(tag, progress))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        guard let tag = AssistantTransferTag(downloadTask.taskDescription) else { return }
        let progress = AssistantModelDownloadProgress(receivedBytes: max(0, fileOffset))
        lastProgress[downloadTask.taskIdentifier] = progress
        continuation.yield(.progress(tag, progress))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lastProgress.removeValue(forKey: task.taskIdentifier)
        guard let error, let tag = AssistantTransferTag(task.taskDescription) else { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if resume == nil && isMirror(task) && (error as NSError).code != NSURLErrorCancelled {
            continuation.yield(.mirrorUnavailable(tag))
        } else {
            continuation.yield(.failed(tag, resume: resume))
        }
    }

    private func isMirror(_ task: URLSessionTask) -> Bool {
        task.originalRequest?.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        continuation.yield(.backgroundEventsFinished)
    }
}

#endif
