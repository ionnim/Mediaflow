import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Brand splash shown while AppRouter restores the session. Mobile uses the Mediaflow intro;
/// Mac and TV use a fading logo.
struct SplashView: View {

    @Environment(\.appState) private var appState

    private let appearDuration: Double = 0.6

    @State private var hasAppeared = false

    var body: some View {
        #if os(iOS)
        MobileSplashView()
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

    static var minimumDisplayDuration: Double {
        #if os(iOS)
        // The movie is 2.4s; allow a short decoding lead-in before the router's cross-fade.
        UIAccessibility.isReduceMotionEnabled ? 1.2 : 2.8
        #else
        1.2
        #endif
    }
}
