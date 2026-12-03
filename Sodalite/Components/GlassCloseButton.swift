#if !os(tvOS)
import SwiftUI

/// A circular glass close button for covers and sheets with their own navigation chrome.
struct GlassCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.title3.weight(.semibold))
                #if os(iOS)
                .foregroundStyle(.primary)
                #else
                .foregroundStyle(.tint)
                #endif
                .padding(12)
                .glassEffect(.regular, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}
#endif
