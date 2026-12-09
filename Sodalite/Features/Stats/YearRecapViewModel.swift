import Foundation
import Observation

@MainActor
protocol YearRecapProviding: AnyObject {
    func yearRecap(year: Int) async throws -> YearRecapReport?
    func yearRecapPoster(itemID: String) async throws -> Data?
}

@MainActor @Observable
final class YearRecapViewModel {
    enum State: Equatable {
        case loading, report(YearRecapReport), unavailable, denied, failed
    }

    private(set) var state: State = .loading
    private let source: any YearRecapProviding
    private let isCurrent: @MainActor () -> Bool
    private var generation: UInt64 = 0

    init(source: any YearRecapProviding, isCurrent: @escaping @MainActor () -> Bool) {
        self.source = source
        self.isCurrent = isCurrent
    }

    func clear() {
        generation &+= 1
        state = .loading
    }

    /// Fetches the currently selected year once. Ignore responses from a replaced presentation.
    @discardableResult
    func refresh(year: Int) async -> Bool {
        let request = generation
        guard accepts(request) else { return false }
        do {
            let report = try await source.yearRecap(year: year)
            guard accepts(request) else { return false }
            if let report {
                state = .report(report)
                return true
            }
            state = .unavailable
        } catch {
            guard accepts(request) else { return false }
            state = Self.isAccessError(error) ? .denied : .failed
        }
        return false
    }

    func poster(for title: YearRecapReport.Title) async -> Data? {
        let request = generation
        guard accepts(request), title.hasPoster, contains(title) else { return nil }
        do {
            let data = try await source.yearRecapPoster(itemID: title.itemId)
            guard accepts(request), contains(title) else { return nil }
            return data
        } catch {
            if accepts(request), Self.isAccessError(error) {
                generation &+= 1
                state = .denied
            }
            return nil
        }
    }

    private func accepts(_ generation: UInt64) -> Bool {
        !Task.isCancelled && generation == self.generation && isCurrent()
    }

    private func contains(_ title: YearRecapReport.Title) -> Bool {
        guard case .report(let report) = state else { return false }
        return report.rewatch == title || report.marathon == title
    }

    private static func isAccessError(_ error: Error) -> Bool {
        if let error = error as? StatisticsServiceError {
            switch error {
            case .accessDenied, .libraryAccessDenied: return true
            default: return false
            }
        }
        if let error = error as? APIError {
            if case .httpError(let code, _) = error, code == 401 || code == 409 { return true }
            return error.isUnauthorized
        }
        return false
    }
}
