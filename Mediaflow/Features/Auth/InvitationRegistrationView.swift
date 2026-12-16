import SwiftUI

struct InvitationRegistrationView: View {
    let invitation: JellyfinInvitationLink
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss

    @State private var flow: JellyfinInvitationRegistration?
    @State private var server: JellyfinServer?
    @State private var credentials = NewUserCredentials()
    @State private var registeredUserID: String?
    @State private var loading = true
    @State private var submitting = false
    @State private var error: String?

    var body: some View {
        ThemeNavigationStack {
            UserProvisioningPage("profile.invitation.register", onClose: { if !submitting { dismiss() } }) {
                if let server {
                    UserProvisioningSection {
                        LabeledContent("profile.invitation.address") {
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(verbatim: server.name)
                                Text(verbatim: invitation.serverURL.absoluteString)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .multilineTextAlignment(.trailing)
                        }
                        .userProvisioningRow()
                    }

                    if registeredUserID == nil {
                        UserProvisioningSection {
                            NewUserFields(credentials: $credentials, minimumPasswordLength: 8)
                                .disabled(submitting)
                        }
                    } else {
                        UserProvisioningSection {
                            Label("profile.invitation.profileReady", systemImage: "checkmark.circle.fill")
                                .userProvisioningRow()
                        }
                    }

                    UserProvisioningSection {
                        Button { Task { await registerAndSignIn(server) } } label: {
                            UserProvisioningRow(
                                registeredUserID == nil ? "profile.invitation.register" : "profile.invitation.signIn",
                                icon: registeredUserID == nil ? "person.badge.plus" : "arrow.right.circle",
                                busy: submitting
                            )
                        }
                        .disabled(submitting || !credentials.isReady(minimum: 8))
                        .accessibilityIdentifier("profiles.invitation.register")
                    }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity)
                        .userProvisioningRow()
                } else {
                    UserProvisioningSection {
                        Button("common.retry") { Task { await loadInvitation() } }
                            .userProvisioningRow()
                    }
                }
                UserProvisioningErrorText(error)
            }
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 450)
        #elseif os(iOS)
        .presentationSizing(.page)
        #endif
        .interactiveDismissDisabled(submitting)
        .task {
            if flow == nil {
                flow = JellyfinInvitationRegistration(link: invitation)
                await loadInvitation()
            }
        }
    }

    private func loadInvitation() async {
        guard let flow else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            server = try await flow.preview(knownServers: dependencies.listKnownServers())
        } catch is CancellationError {
        } catch {
            self.error = UserProvisioningError.message(for: error)
        }
    }

    private func registerAndSignIn(_ server: JellyfinServer) async {
        guard !submitting, let flow, credentials.isReady(minimum: 8) else { return }
        let username = credentials.trimmedUsername
        let password = credentials.password
        submitting = true
        error = nil
        defer { submitting = false }
        do {
            if registeredUserID == nil {
                registeredUserID = try await flow.redeem(username: username, password: password)
            }
            guard let registeredUserID else { return }
            let result = try await flow.login(username: username, password: password, server: server, createdUserID: registeredUserID)
            try dependencies.saveSession(server: server, user: result.user, token: result.accessToken, password: password)
            appState.setAuthenticated(server: server, user: result.user)
            credentials = NewUserCredentials()
            dismiss()
            Task { @MainActor in
                await dependencies.applySeerrSession(
                    forJellyfinUserID: result.user.id,
                    jellyfinServerID: server.id,
                    freshJellyfinPassword: password
                )
            }
            NotificationCenter.default.post(name: .loginDidComplete, object: nil)
        } catch {
            self.error = UserProvisioningError.message(for: error)
        }
    }
}

struct InvitationLinkEntryView: View {
    @Environment(\.appState) private var appState
    @State private var address = ""
    @State private var invalid = false

    var body: some View {
        UserProvisioningPage("profile.invitation.open") {
            UserProvisioningSection {
                TextField("profile.invitation.link", text: $address)
                    .verbatimTextEntry(.url)
                    .accessibilityIdentifier("profiles.invitation.link")
                    .userProvisioningRow()
            }
            UserProvisioningSection {
                Button {
                    let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let url = URL(string: value), let invitation = JellyfinInvitationLink.parse(url) else {
                        invalid = true
                        return
                    }
                    invalid = false
                    address = ""
                    if appState.pendingInvitation == nil { appState.pendingInvitation = invitation }
                } label: {
                    UserProvisioningRow("profile.invitation.open", icon: "link")
                }
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if invalid {
                UserProvisioningErrorText(String(localized: "profile.invitation.invalid", defaultValue: "Enter the complete invitation link."))
            }
        }
    }
}
