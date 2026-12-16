import Foundation
import Observation

@MainActor
protocol YearRecapProviding: AnyObject {
    func yearRecap(year: Int) async throws -> YearRecapReport?
    func yearRecapHighlights(for report: YearRecapReport) async throws -> YearRecapHighlights?
    func yearRecapPoster(itemID: String) async throws -> Data?
}

/// Persist only that this server's profile has seen its first story on this device.
/// A failed or empty check leaves the next launch eligible. Never retry mid-session.
@MainActor
final class YearRecapLaunch {
    private let defaults: UserDefaults
    private var attempted = Set<ProfileRef>()

    init(defaults: UserDefaults) { self.defaults = defaults }

    private func key(_ profile: ProfileRef) -> String {
        "yearRecap.firstShownYear." + profile.compositeID
    }

    func shouldCheck(_ profile: ProfileRef) -> Bool {
        !attempted.contains(profile) && defaults.object(forKey: key(profile)) == nil
    }

    func prepare(profile: ProfileRef, year: Int, source: any YearRecapProviding,
                 isCurrent: @MainActor () -> Bool) async -> YearRecapReport? {
        guard !Task.isCancelled, shouldCheck(profile), isCurrent() else { return nil }
        attempted.insert(profile)
        guard let report = try? await source.yearRecap(year: year), report.year == year, report.empty == nil,
              !Task.isCancelled, isCurrent(), defaults.object(forKey: key(profile)) == nil else { return nil }
        return report
    }

    func markPresented(_ profile: ProfileRef, year: Int) {
        guard defaults.object(forKey: key(profile)) == nil else { return }
        defaults.set(year, forKey: key(profile))
    }
}

nonisolated struct YearRecapRequests: Equatable, Sendable {
    let serverID: String
    let userID: Int
    let sessionGeneration: UInt64
    let count: Int
}

@MainActor @Observable
final class YearRecapViewModel {
    enum State: Equatable {
        case loading, report(YearRecapReport), unavailable, denied, failed
    }

    private(set) var state: State = .loading
    private(set) var preparing: YearRecapReport?
    private(set) var highlights: YearRecapHighlights?
    private(set) var requests: YearRecapRequests?
    private let source: any YearRecapProviding
    private let isCurrent: @MainActor () -> Bool
    private var generation: UInt64 = 0

    init(source: any YearRecapProviding, isCurrent: @escaping @MainActor () -> Bool) {
        self.source = source
        self.isCurrent = isCurrent
    }

    func clear() {
        generation &+= 1
        preparing = nil
        highlights = nil
        requests = nil
        state = .loading
    }

    /// Fetches the currently selected year once. Ignore responses from a replaced presentation.
    @discardableResult
    func refresh(year: Int, initialReport: YearRecapReport? = nil,
                 loadRequests: @MainActor @Sendable (YearRecapReport) async -> YearRecapRequests? = { _ in nil }) async -> Bool {
        clear()
        let request = generation
        guard accepts(request) else { return false }
        do {
            let report: YearRecapReport?
            if let initialReport, initialReport.year == year { report = initialReport }
            else { report = try await source.yearRecap(year: year) }
            guard accepts(request) else { return false }
            if let report {
                // The cover can paint immediately. Publish the navigable deck only once,
                // after BOTH optional sources have finished for this particular refresh.
                if report.empty == nil { preparing = report }
                async let count = loadRequests(report)
                let details = try await loadHighlights(for: report)
                let result = await count
                guard accepts(request) else { return false }
                highlights = details
                requests = result
                preparing = nil
                state = .report(report)
                return true
            }
            state = .unavailable
        } catch {
            guard accepts(request) else { return false }
            clear()
            state = Self.isAccessError(error) ? .denied : .failed
        }
        return false
    }

    private func loadHighlights(for report: YearRecapReport) async throws -> YearRecapHighlights? {
        do {
            return try await source.yearRecapHighlights(for: report)
        } catch {
            if Self.isAccessError(error) || error is CancellationError { throw error }
            return nil
        }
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
                clear()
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
        let story = YearRecapStory(report, highlights: highlights)
        return story.movie == title || story.series == title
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
