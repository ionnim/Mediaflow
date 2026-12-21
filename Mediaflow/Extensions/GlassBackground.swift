import SwiftUI

struct GraphiteGlassBackground: View {
    #if os(tvOS)
    @Environment(\.pageBackground) private var pageBackground
    #endif
    var body: some View {
        #if os(iOS)
        BackgroundStyle.graphiteGlass.mobileSurface.ignoresSafeArea()
        #elseif os(tvOS)
        pageBackground.ignoresSafeArea()
        #else
        // Graphite is the only theme that is not opaque on its own, so its tone used to come from
        // whatever each surface happened to leave behind it: the system backdrop on the tab shell,
        // an isolation plate on covers and sheets. Measured on the Apple TV, that was modal
        // luminance 41 against 4. The base makes it one tone everywhere (upstream #131).
        ZStack {
            Color.Theme.surfaceElevated
            Rectangle().fill(.regularMaterial)
        }
        .ignoresSafeArea()
        #endif
    }
}

extension View {
    func glassBackground() -> some View {
        background { GraphiteGlassBackground() }
    }

    func themedStaticBackground() -> some View {
        modifier(ThemedStaticBackgroundModifier())
    }

    func themedRootBackground() -> some View {
        modifier(ThemedRootBackgroundModifier())
    }

    func themedPresentationBackground() -> some View {
        modifier(ThemedPresentationBackgroundModifier())
    }

    @ViewBuilder
    func mobileDarkPageBackground() -> some View {
        #if os(iOS)
        modifier(MobileDarkPageBackgroundModifier())
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Gives pages with native list or sheet backgrounds the same dark surface as the tab shell.
private struct MobileDarkPageBackgroundModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pageBackground) private var pageBackground

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
            .background {
                if colorScheme == .dark {
                    pageBackground.ignoresSafeArea()
                }
            }
    }
}
#endif

private struct IsolatedThemedSurface<Content: View>: View {
    let theme: ResolvedAppearanceTheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AppBackgroundView(style: theme.background)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ThemedRootBackgroundModifier: ViewModifier {
    @Environment(\.appearanceTheme) private var theme
    func body(content: Content) -> some View {
        IsolatedThemedSurface(theme: theme) {
            content
        }
    }
}

private struct ThemedPresentationBackgroundModifier: ViewModifier {
    @Environment(\.appearanceTheme) private var theme

    @ViewBuilder
    func body(content: Content) -> some View {
        let surface = IsolatedThemedSurface(theme: theme) {
            content
        }

        #if os(iOS)
        surface.presentationBackground(.clear)
        #else
        surface
        #endif
    }
}

private struct ThemedStaticBackgroundModifier: ViewModifier {
    @Environment(\.appearanceTheme) private var theme
    func body(content: Content) -> some View {
        content.background {
            #if os(iOS)
            theme.background.mobileSurface.ignoresSafeArea()
            #else
            // The same plate the isolated surfaces carry. Graphite Glass is a material and a tvOS
            // fullScreenCover keeps its presenter composited, so without this a backdrop-less page
            // samples the screen it was opened from.
            ZStack {
                Color.black.ignoresSafeArea()
                AppBackgroundView(style: theme.background)
            }
            #endif
        }
    }
}
