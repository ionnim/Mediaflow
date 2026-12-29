#if os(iOS)
import Foundation
import UIKit

/// Only active background windows use this session. Keep foreground requests
/// on the shared, latency-sensitive HTTP client. The persistent queue, not a
/// URLSession task identifier, is the source of truth after process death.
nonisolated final class SpotlightTransfer: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let identifier = AppBrand.bundleIdentifier + ".spotlight.transfers"
    static let shared = SpotlightTransfer()

    private struct Request {
        let task: URLSessionTask
        let bodyFile: URL?
        let continuation: CheckedContinuation<Data, Error>
        var bytes = Data()
        var invalid = false
    }

    private let lock = NSLock()
    private var requests = [Int: Request]()
    private let folder = URL.cachesDirectory.appendingPathComponent("MediaflowSpotlightTransfers", isDirectory: true)
    private let maximum = 4 + SpotlightServer.Batch.maximum * (65536 + 36)

    // Constructed and used on the main actor. Network callbacks use the lock above.
    @MainActor private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 180
        config.httpMaximumConnectionsPerHost = 2
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    @MainActor func reconnect() {
        // Old requests have no live policy check or waiter after a process restart.
        // Leave their durable rows pending until the signed-in viewer is confirmed.
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            for task in tasks where !self.lock.withLock({ self.requests[task.taskIdentifier] != nil }) {
                task.cancel()
            }
        }
    }

    @MainActor func cancelAll() {
        let tasks = lock.withLock { requests.values.map(\.task) }
        for task in tasks { task.cancel() }
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor func transfer(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        guard UIApplication.shared.isProtectedDataAvailable else { throw CancellationError() }
        var input = request
        let task: URLSessionTask
        var bodyFile: URL?
        if let payload = input.httpBody {
            // The plugin accepts an authenticated POST. Only its short, credential-free
            // list of IDs and revision goes into the file required by background uploads.
            guard payload.count <= 4096 else { throw APIError.invalidResponse }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                   attributes: [.protectionKey: FileProtectionType.complete])
            let url = folder.appendingPathComponent(UUID().uuidString)
            try payload.write(to: url, options: [.atomic, .completeFileProtection])
            bodyFile = url
            input.httpBody = nil
            task = session.uploadTask(with: input, fromFile: url)
            task.taskDescription = url.lastPathComponent
        } else {
            task = session.downloadTask(with: input)
        }
        task.priority = URLSessionTask.lowPriority
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    requests[task.taskIdentifier] = Request(task: task, bodyFile: bodyFile, continuation: continuation)
                }
                if Task.isCancelled { cancel(task) } else { task.resume() }
            }
        } onCancel: { self.cancel(task) }
    }

    private func cancel(_ task: URLSessionTask) {
        task.cancel()
        let request = lock.withLock { requests.removeValue(forKey: task.taskIdentifier) }
        if let file = request?.bodyFile { try? FileManager.default.removeItem(at: file) }
        request?.continuation.resume(throwing: CancellationError())
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            let id = dataTask.taskIdentifier
            guard let count = requests[id]?.bytes.count else { return }
            if data.count > maximum - count { requests[id]?.invalid = true }
            else { requests[id]?.bytes.append(data) }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let data = (size ?? Int.max) <= 4 * 1024 * 1024 ? try? Data(contentsOf: location) : nil
        lock.withLock {
            if let data { requests[downloadTask.taskIdentifier]?.bytes = data }
            else { requests[downloadTask.taskIdentifier]?.invalid = true }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let job = lock.withLock { requests.removeValue(forKey: task.taskIdentifier) }
        if let name = task.taskDescription, UUID(uuidString: name) != nil {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        guard let job else { return }
        let result = Result<Data, Error> {
            if let error = error as? URLError, error.code == .cancelled { throw CancellationError() }
            if let error = error as? URLError, error.code == .timedOut { throw APIError.timeout }
            if let error { throw APIError.networkError(error) }
            guard let response = task.response as? HTTPURLResponse,
                  response.url == task.originalRequest?.url else { throw APIError.invalidResponse }
            if response.statusCode == 401 { throw APIError.unauthorized(message: nil) }
            if response.statusCode == 429, let wait = HTTPRateLimit(response.value(forHTTPHeaderField: "Retry-After")) {
                throw wait
            }
            guard response.statusCode == 200 else {
                throw APIError.httpError(statusCode: response.statusCode, data: nil)
            }
            guard !job.invalid, !job.bytes.isEmpty else { throw APIError.invalidResponse }
            return job.bytes
        }
        job.continuation.resume(with: result)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        ServerTrustDelegate.shared.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in DownloadRelaunch.sessionFinishedEvents(Self.identifier) }
    }
}
#endif
