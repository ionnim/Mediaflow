import Testing
import Foundation
@testable import Mediaflow

/// A UIKit player hosting controller starts with a fresh SwiftUI environment. The dark player
/// theme needs to be injected at that boundary, just like the tint.
struct PlayerThemeBoundaryTests {

    @Test func theUnsetEnvironmentUsesTheDarkAccent() {
        #expect(ResolvedAppearanceTheme.default.palette.control == .white)
    }

    /// The single place that has to put the environment back.
    @Test func theHostingBoundaryReinjectsTheTheme() throws {
        let source = try sourceFile("Mediaflow/Player/PlayerHostController.swift")

        #expect(source.contains("let themedOverlay = overlay"))
        #expect(source.contains("UIHostingController(rootView: themedOverlay)"))
        #expect(source.contains(#".environment(\.appearanceTheme, theme)"#))
    }

    /// Both launchers read the theme on the SwiftUI side, where it is still valid, and carry it over
    /// by hand. Reading it any deeper is reading it below the boundary, which is the defect.
    @Test func bothLaunchersCarryTheThemeAcross() throws {
        for path in ["Mediaflow/Player/PlayerLauncher.swift", "Mediaflow/Player/LivePlayerLauncher.swift"] {
            let source = try sourceFile(path)
            #expect(source.contains(#"@Environment(\.appearanceTheme)"#), "\(path) does not read the theme")
            #expect(source.contains("theme: appearanceTheme"), "\(path) does not hand it to the host")
        }
    }

    /// The player draws on a dark surface even when the browsing window follows a light appearance.
    @Test func thePlayerTreeAvoidsTheWindowAccentAsset() throws {
        let offenders = try swiftFiles(under: "Mediaflow/Player")
            .filter { try sourceFile($0).contains("accentColor") }

        #expect(offenders.isEmpty, "accentColor in \(offenders)")
    }

    // MARK: - Helpers

    private var repository: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func swiftFiles(under relativePath: String) throws -> [String] {
        let root = repository.appendingPathComponent(relativePath)
        let found = FileManager.default.enumerator(atPath: root.path)?
            .compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") }
            .map { "\(relativePath)/\($0)" } ?? []
        #expect(!found.isEmpty, "no sources found under \(relativePath)")
        return found
    }
}
