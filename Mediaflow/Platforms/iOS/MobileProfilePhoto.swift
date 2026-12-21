import PhotosUI
import SwiftUI

/// Bound to the profile that opened the picker, even while Photos fetches an iCloud original.
struct MobileProfilePhoto<Avatar: View>: View {
    let identity: StatisticsIdentity
    @ViewBuilder let avatar: () -> Avatar
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var showsPicker = false
    @State private var selection: PhotosPickerItem?
    @State private var draft: Draft?
    @State private var readFailed = false

    private struct Draft: Identifiable {
        let id = UUID()
        let photo: JellyfinProfilePhoto
        let preview: UIImage
    }

    var body: some View {
        Button {
            showsPicker = true
        } label: {
            avatar()
                .overlay(alignment: .bottomTrailing) {
                    Group {
                        if selection == nil {
                            Image(systemName: "pencil").font(.caption.bold())
                        } else {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
                    .glassEffect(.regular, in: .circle)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("settings.mobile.profile.photo.change")
        .disabled(selection != nil)
        .photosPicker(isPresented: $showsPicker, selection: $selection, matching: .images,
                      preferredItemEncoding: .current)
        .task(id: selection) {
            guard let selection else { return }
            defer { self.selection = nil }
            guard let data = try? await selection.loadTransferable(type: Data.self),
                  let photo = await JellyfinProfilePhoto.prepare(data),
                  let image = UIImage(data: photo.jpeg) else {
                if !Task.isCancelled { readFailed = true }
                return
            }
            guard !Task.isCancelled, identity.isCurrent(appState: appState, dependencies: dependencies) else { return }
            draft = Draft(photo: photo, preview: image)
        }
        .alert("settings.mobile.profile.photo.readFailed", isPresented: $readFailed) {
            Button("common.ok", role: .cancel) {}
        }
        .sheet(item: $draft) { draft in
            Preview(draft: draft, identity: identity)
                .presentationDetents([.medium, .large])
        }
    }

    private struct Preview: View {
        let draft: Draft
        let identity: StatisticsIdentity
        @Environment(\.dependencies) private var dependencies
        @Environment(\.dismiss) private var dismiss
        @State private var saving = false
        @State private var failure: LocalizedStringKey?

        var body: some View {
            NavigationStack {
                VStack(spacing: 18) {
                    Image(uiImage: draft.preview)
                        .resizable().scaledToFit()
                        .frame(maxWidth: 216, maxHeight: 216)
                        .clipShape(Circle())
                        .accessibilityLabel("settings.mobile.profile.photo.title")
                    Text("settings.mobile.profile.photo.visibility")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let failure {
                        Text(failure).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MobileSettingsAppearance.background.ignoresSafeArea())
                .mobileSettingsTitle("settings.mobile.profile.photo.title")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("common.cancel") { dismiss() }.disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving {
                            ProgressView()
                        } else {
                            Button("common.save") { saving = true }
                        }
                    }
                }
            }
            .interactiveDismissDisabled(saving)
            .task(id: saving) {
                guard saving else { return }
                failure = nil
                do {
                    try await dependencies.saveProfilePhoto(draft.photo, for: identity)
                    dismiss()
                } catch is CancellationError {
                    dismiss()
                } catch {
                    failure = (error as? APIError)?.isUnauthorized == true
                        ? "settings.mobile.profile.photo.denied" : "settings.mobile.profile.photo.saveFailed"
                    saving = false
                }
            }
        }
    }
}
