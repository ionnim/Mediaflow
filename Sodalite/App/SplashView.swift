import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// Mediaflow branding shown while AppRouter restores the session.
struct SplashView: View {

    @Environment(\.appState) private var appState
    var onPlaybackFinished: (@MainActor () -> Void)?

    private let appearDuration: Double = 0.6

    @State private var hasAppeared = false

    var body: some View {
        #if os(iOS) || os(tvOS)
        AnimatedSplashView(onPlaybackFinished: onPlaybackFinished)
            #if os(tvOS)
            .overlay(alignment: .bottom) {
                if appState.isCloudSyncProbing {
                    cloudSyncStatus
                        .environment(\.colorScheme, .dark)
                        .padding(.bottom, 96)
                }
            }
            #endif
        #else
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(.mediaflowLogo)
                    .resizable()
                    .renderingMode(.template)
                    .foregroundStyle(.white)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 280, height: 280)
                    .scaleEffect(hasAppeared ? 1.0 : 0.8)
                    .opacity(hasAppeared ? 1.0 : 0.0)
                    .accessibilityHidden(true)

                if appState.isCloudSyncProbing {
                    cloudSyncStatus
                }
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: appearDuration)) {
                hasAppeared = true
            }
        }
        #endif
    }

    private var cloudSyncStatus: some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(.white)
            Text("cloudSync.launch.loading", bundle: .main)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    static var minimumDisplayDuration: Duration {
        #if os(iOS) || os(tvOS)
        UIAccessibility.isReduceMotionEnabled ? .milliseconds(1_200) : .milliseconds(2_800)
        #else
        .milliseconds(1_200)
        #endif
    }

    static var launchTransition: AnyTransition {
        #if os(tvOS)
        .asymmetric(insertion: .identity,
                    removal: .modifier(active: TelevisionSplashExit(progress: 1),
                                       identity: TelevisionSplashExit(progress: 0)))
        #else
        .opacity
        #endif
    }
}

#if os(tvOS)
private struct TelevisionSplashExit: ViewModifier, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let dimming = min(1, progress * 2)
        let coverOpacity = min(1, (1 - progress) * 2)
        // Fade the logo into the launch background, then reveal the page from that background.
        content
            .opacity(progress < 0.5 ? 1 : 0)
            .overlay {
                Color(.mediaflowLaunchBackground)
                    .ignoresSafeArea()
                    .opacity(dimming)
            }
            .opacity(coverOpacity)
    }
}
#endif
