import Foundation
import SwiftUI
import ImageIO
import Observation

@MainActor
protocol YearRecapProviding: AnyObject {
    func yearRecap(year: Int) async throws -> YearRecapReport?
    func yearRecapHighlights(for report: YearRecapReport) async throws -> YearRecapHighlights?
    func yearRecapPortrait(actor: String) async throws -> Data?
    func yearRecapGenrePosters(_ itemIDs: [String], genre: String) async throws -> Set<String>
    func yearRecapPoster(itemID: String) async throws -> Data?
    func yearRecapWatched(_ matches: [YearRecapMatch], report: YearRecapReport) async throws -> Int?
}

extension YearRecapProviding {
    func yearRecapPortrait(actor: String) async throws -> Data? { nil }
    func yearRecapGenrePosters(_ itemIDs: [String], genre: String) async throws -> Set<String> { [] }
    func yearRecapWatched(_ matches: [YearRecapMatch], report: YearRecapReport) async throws -> Int? { nil }
}

nonisolated struct YearRecapMatch: Encodable, Equatable, Sendable {
    let tmdbId: Int
    let type: String
    let seasons: [Int]
    let createdUtcMs: Int64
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
    var available: Int? = nil
    var watched: Int? = nil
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
    private(set) var tints: [String: Color] = [:]
    private(set) var actorPortrait: Data?
    private(set) var genrePosterIDs: Set<String> = []
    private(set) var posters: [String: Data] = [:]
    @ObservationIgnored private var downloads: [String: Task<Data?, Never>] = [:]
    private let source: any YearRecapProviding
    private let isCurrent: @MainActor () -> Bool
    private var generation: UInt64 = 0

    init(source: any YearRecapProviding, isCurrent: @escaping @MainActor () -> Bool) {
        self.source = source
        self.isCurrent = isCurrent
    }

    func clear() {
        generation &+= 1
        for download in downloads.values { download.cancel() }
        downloads.removeAll()
        posters.removeAll()
        actorPortrait = nil
        genrePosterIDs.removeAll()
        tints.removeAll()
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
        let cover = PerformanceIntervals.shared.begin(.recapOpen)
        let ready = PerformanceIntervals.shared.begin(.recapReady)
        defer {
            let outcome: PerformanceReport.Outcome = accepts(request) ? .failed : .cancelled
            if cover.isOpen { cover.finish(outcome) }
            if ready.isOpen { ready.finish(outcome) }
        }
        do {
            let report: YearRecapReport?
            if let initialReport, initialReport.year == year { report = initialReport }
            else { report = try await source.yearRecap(year: year) }
            guard accepts(request) else { return false }
            if let report {
                if report.empty == nil { preparing = report }
                cover.finish(report.empty == nil ? .success : .empty)
                async let count = loadRequests(report)
                let details = try await loadHighlights(for: report)
                guard accepts(request) else { return false }
                highlights = details
                preparing = nil
                state = .report(report)
                ready.finish(report.empty == nil ? .success : .empty)
                // Publish a navigable, fixed-length story before optional Seerr I/O completes.
                let result = await count
                guard accepts(request) else { return false }
                requests = result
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

    func matches(_ matches: [YearRecapMatch], report: YearRecapReport) async -> Int? {
        let request = generation
        guard accepts(request) else { return nil }
        do {
            let result = try await source.yearRecapWatched(matches, report: report)
            return accepts(request) ? result : nil
        } catch {
            if accepts(request), Self.isAccessError(error) {
                clear()
                state = .denied
            }
            return nil
        }
    }

    /// Optional art belongs to the current presentation, never to the persistent catalogue cache.
    /// The caller owns this task and cancels it when the story changes.
    func loadArtwork(after cover: YearRecapReport.Title? = nil) async {
        let request = generation
        guard case .report(let report) = state, accepts(request) else { return }
        if let cover { _ = await poster(for: cover) }
        guard accepts(request) else { return }
        let story = YearRecapStory(report, highlights: highlights)
        if story.slides.contains(.actor), let actor = story.spotlight?.actor {
            do {
                let portrait = try await source.yearRecapPortrait(actor: actor.name)
                guard accepts(request) else { return }
                actorPortrait = portrait
            } catch {
                if accepts(request), Self.isAccessError(error) {
                    clear()
                    state = .denied
                }
            }
        }
        let ids = story.artworkQueue.map(\.itemId)
        guard accepts(request), !ids.isEmpty, let genre = story.genres.first else { return }
        do {
            let matches = try await source.yearRecapGenrePosters(ids, genre: genre.name)
            guard accepts(request) else { return }
            genrePosterIDs = matches.intersection(ids)
        } catch {
            if accepts(request), Self.isAccessError(error) {
                clear()
                state = .denied
            }
        }
    }

    func poster(for title: YearRecapReport.Title) async -> Data? {
        guard title.hasPoster, isCurrent(), contains(title) else { return nil }
        if let data = posters[title.id] { return data }
        if let download = downloads[title.id] { return await download.value }
        let request = generation
        let download = Task { await self.fetch(title) }
        downloads[title.id] = download
        let data = await download.value
        guard accepts(request) else { return nil }
        downloads[title.id] = nil
        if let data {
            posters[title.id] = data
            tints[title.id] = Self.tint(data)
        }
        return data
    }

    private static func tint(_ data: Data) -> Color? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0,
                [kCGImageSourceCreateThumbnailFromImageAlways: true,
                 kCGImageSourceThumbnailMaxPixelSize: 24] as CFDictionary),
              let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let maxChannel = Double(max(1, pixel[0], pixel[1], pixel[2]))
        return Color(red: Double(pixel[0])/maxChannel, green: Double(pixel[1])/maxChannel, blue: Double(pixel[2])/maxChannel)
    }

    private func fetch(_ title: YearRecapReport.Title) async -> Data? {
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
        return story.posterTitles.contains { $0.id == title.id }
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
