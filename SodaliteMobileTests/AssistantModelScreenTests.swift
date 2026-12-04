import MediaflowAI
import SwiftUI
import UIKit
import XCTest
@testable import Mediaflow

nonisolated final class AssistantModelScreenTests: XCTestCase {
    @MainActor
    func testCatalogRendersInDeviceWindow() async throws {
        let catalog = NavigationStack { AssistantModelSettingsView() }
        try await capture(catalog, named: "Assistant model catalog", style: .light)
        try await capture(catalog, named: "Assistant model catalog dark", style: .dark)
    }

    @MainActor
    func testDownloadProgressRendersInDeviceWindow() async throws {
        let progress = AssistantModelDownloadProgress(receivedBytes: 40_000_000, bytesPerSecond: 4_000_000, sampledAt: .now)
        let screen = NavigationStack {
            MobileSettingsForm(title: "settings.assistant.model") {
                Section {
                    AssistantModelDownloadProgressView(progress: progress, expectedBytes: 120_000_000)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .mobileSettingsRow()
                }
            }
        }
        try await capture(screen, named: "Assistant download speed", style: .light)
    }

    @MainActor
    func testRecommendationSourceAndCountsRenderInDeviceWindow() async throws {
        let candidates = (1...12).map { JellyfinItem(id: "\($0)", name: "Film \($0)", type: .movie) }
        let evidence = [MobileMovieRecommendations.Signal(item: candidates[0], watchRank: 0,
                                                          isFavorite: true, rating: 9, reaction: .dislike)]
        let input = MobileMovieRecommendations.ModelInput(candidates: candidates.count, evidence: evidence)
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: ["1", "3"],
            model: .init(provider: .local(.embedding), outcome: .selected(5), input: input), elapsed: .milliseconds(500))
        let screen = ScrollView {
            VStack(spacing: 16) {
                MobileAssistantDiagnostics(batch: batch, cardIndex: 0, reusedResult: false, isExpanded: .constant(true))
                MobileAssistantDiagnostics(batch: batch, cardIndex: 1, reusedResult: true, isExpanded: .constant(false))
            }
            .padding()
        }
        try await capture(screen, named: "Home assistant diagnostics", style: .light)
    }

    @MainActor
    private func capture(_ view: some View, named name: String, style: UIUserInterfaceStyle) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "ru")))
        window.rootViewController = host
        window.overrideUserInterfaceStyle = style
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        try await Task.sleep(for: .milliseconds(200))
        let bounds = host.view.bounds
        XCTAssertGreaterThan(bounds.width, 0)
        XCTAssertGreaterThan(bounds.height, 0)
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
