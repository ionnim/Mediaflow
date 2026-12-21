import SwiftUI

private struct DependencyContainerKey: EnvironmentKey {
    // Shared singleton, NOT a fresh instance (a fresh container spawns a zombie MusicPlaybackCoordinator that clears system Now-Playing).
    static let defaultValue = DependencyContainer.shared
}

private struct AppStateKey: EnvironmentKey {
    static let defaultValue = AppState.shared
}

private struct AppearanceThemeKey: EnvironmentKey {
    static let defaultValue = ResolvedAppearanceTheme.default
}

extension EnvironmentValues {
    /// A mounted Home can still be behind the launch film, a picker or a PIN challenge.
    @Entry var performanceRootAvailable = false
    @Entry var pendingHomePlay: PlayMeasurement? = nil

    var dependencies: DependencyContainer {
        get { self[DependencyContainerKey.self] }
        set { self[DependencyContainerKey.self] = newValue }
    }

    var appState: AppState {
        get { self[AppStateKey.self] }
        set { self[AppStateKey.self] = newValue }
    }

    var appearanceTheme: ResolvedAppearanceTheme {
        get { self[AppearanceThemeKey.self] }
        set { self[AppearanceThemeKey.self] = newValue }
    }

    var pageBackground: Color {
        #if os(iOS)
        appearanceTheme.background.mobileSurface
        #elseif os(tvOS)
        appearanceTheme.colorScheme == .dark ? .black : .white
        #else
        .black
        #endif
    }
}
