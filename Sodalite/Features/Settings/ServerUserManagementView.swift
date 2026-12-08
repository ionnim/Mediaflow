import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#elseif os(macOS)
import AppKit
#endif

struct ServerUserManagementView: View {
    let administration: JellyfinUserAdministration

    var body: some View {
        UserProvisioningPage("profile.userManagement.title") {
            UserProvisioningSection {
                NavigationLink {
                    ManualServerUserView(administration: administration)
                } label: {
                    UserProvisioningRow("profile.userManagement.manual", icon: "person.badge.plus")
                }
                .accessibilityIdentifier("profiles.serverUser.manual")

                NavigationLink {
                    ServerInvitationView(administration: administration)
                } label: {
                    UserProvisioningRow("profile.userManagement.invite", icon: "envelope")
                }
                .accessibilityIdentifier("profiles.serverUser.invite")
            }
        }
        .disabled(!administration.isCurrent)
    }
}

private struct ManualServerUserView: View {
    let administration: JellyfinUserAdministration
    @Environment(\.dismiss) private var dismiss
    @State private var credentials = NewUserCredentials()
    @State private var busy = false
    @State private var created: JellyfinUser?
    @State private var error: String?

    var body: some View {
        UserProvisioningPage("profile.userManagement.manual") {
            if let created {
                UserProvisioningSection {
                    Label {
                        Text(String(localized: "profile.userManagement.created", defaultValue: "Profile “\(created.name)” was created."))
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    .userProvisioningRow()
                    Button("common.done") { dismiss() }
                        .userProvisioningRow()
                }
            } else {
                UserProvisioningSection {
                    NewUserFields(credentials: $credentials, minimumPasswordLength: 1)
                        .disabled(busy)
                }
                UserProvisioningSection {
                    Button { Task { await create() } } label: {
                        UserProvisioningRow("profile.userManagement.create", icon: "person.badge.plus", busy: busy)
                    }
                    .disabled(busy || !credentials.isReady(minimum: 1) || !administration.isCurrent)
                    .accessibilityIdentifier("profiles.serverUser.create")
                }
                UserProvisioningErrorText(error)
            }
        }
    }

    private func create() async {
        guard !busy, credentials.isReady(minimum: 1) else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            created = try await administration.createUser(username: credentials.trimmedUsername, password: credentials.password)
            credentials = NewUserCredentials()
        } catch {
            self.error = UserProvisioningError.message(for: error)
        }
    }
}

private struct ServerInvitationView: View {
    let administration: JellyfinUserAdministration
    @Environment(\.dismiss) private var dismiss
    @State private var options: InvitationOptions?
    @State private var permissions = InvitationPermissions()
    @State private var invitation: CreatedInvitation?
    @State private var busy = true
    @State private var error: String?
    @State private var copied = false

    var body: some View {
        UserProvisioningPage("profile.userManagement.invite") {
            if !administration.isCurrent {
                UserProvisioningErrorText(UserProvisioningError.denied.localizedDescription)
            } else if let invitation {
                invitationActions(invitation)
            } else if let options {
                permissionsForm(options)
                UserProvisioningErrorText(error)
            } else if busy {
                ProgressView().frame(maxWidth: .infinity)
                    .userProvisioningRow()
            } else {
                UserProvisioningErrorText(error)
                UserProvisioningSection {
                    Button("common.retry") { Task { await load() } }
                        .userProvisioningRow()
                }
            }
        }
        .task {
            if options == nil, invitation == nil { await load() }
        }
    }

    @ViewBuilder
    private func permissionsForm(_ options: InvitationOptions) -> some View {
        UserProvisioningSection("profile.invitation.libraries") {
            Toggle("profile.invitation.allLibraries", isOn: $permissions.allLibraries)
                .userProvisioningRow()
            if !permissions.allLibraries {
                ForEach(options.libraries) { library in
                    Toggle(isOn: selected(library.id)) { Text(verbatim: library.name) }
                        .userProvisioningRow()
                }
            }
        }
        .disabled(busy)

        UserProvisioningSection("profile.invitation.playback") {
            Toggle("profile.invitation.transcoding", isOn: $permissions.allowTranscoding)
                .userProvisioningRow()
            Toggle("profile.invitation.downloads", isOn: $permissions.allowDownloads)
                .userProvisioningRow()
            Toggle("profile.invitation.liveTv", isOn: $permissions.allowLiveTv)
                .userProvisioningRow()
        }
        .disabled(busy)

        UserProvisioningSection {
            LabeledContent("profile.invitation.address") {
                Text(verbatim: options.address.absoluteString)
                    .multilineTextAlignment(.trailing)
            }
            .userProvisioningRow()
            Button { Task { await create(options) } } label: {
                UserProvisioningRow("profile.invitation.create", icon: "link", busy: busy)
            }
            .disabled(busy || (!permissions.allLibraries && permissions.libraryIds.isEmpty))
            .accessibilityIdentifier("profiles.invitation.create")
        }
    }

    @ViewBuilder
    private func invitationActions(_ invitation: CreatedInvitation) -> some View {
        UserProvisioningSection {
            Text("profile.invitation.ready")
                .userProvisioningRow()
            LabeledContent("profile.invitation.expires") {
                Text(invitation.expiresAt, format: .dateTime.day().month().hour().minute())
            }
            .userProvisioningRow()
        }
        UserProvisioningSection {
            #if os(tvOS)
            if let code = PlatformImage.qrCode(for: invitation.link.shareURL) {
                VStack(spacing: 16) {
                    Image(platformImage: code)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 280, height: 280)
                        .padding(20)
                        .background(.white, in: .rect(cornerRadius: 16))
                        .privacySensitive()
                        .accessibilityHidden(true)
                    Text("profile.invitation.scan")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .userProvisioningRow()
            }
            #else
            ShareLink(item: invitation.link.shareURL) {
                UserProvisioningRow("profile.invitation.share", icon: "square.and.arrow.up")
            }
            Button { copy(invitation) } label: {
                UserProvisioningRow(
                    copied ? "profile.invitation.copied" : "profile.invitation.copy",
                    icon: copied ? "checkmark" : "document.on.document"
                )
            }
            #endif
            Button("common.done") { dismiss() }
                .userProvisioningRow()
        }
    }

    private func selected(_ id: UUID) -> Binding<Bool> {
        Binding {
            permissions.libraryIds.contains(id)
        } set: { selected in
            if selected { permissions.libraryIds.insert(id) }
            else { permissions.libraryIds.remove(id) }
        }
    }

    private func load() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let latest = try await administration.invitationOptions()
            permissions.libraryIds.formIntersection(Set(latest.libraries.map(\.id)))
            options = latest
        } catch is CancellationError {
        } catch {
            self.error = UserProvisioningError.message(for: error)
        }
    }

    private func create(_ options: InvitationOptions) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            invitation = try await administration.createInvitation(permissions: permissions, options: options)
        } catch UserProvisioningError.librariesChanged {
            self.options = nil
            error = UserProvisioningError.librariesChanged.localizedDescription
        } catch {
            self.error = UserProvisioningError.message(for: error)
        }
    }

    #if !os(tvOS)
    private func copy(_ invitation: CreatedInvitation) {
        #if os(iOS)
        UIPasteboard.general.setItems(
            [[UTType.url.identifier: invitation.link.shareURL]],
            options: [.localOnly: true, .expirationDate: invitation.expiresAt]
        )
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(invitation.link.shareURL.absoluteString, forType: .string)
        #endif
        copied = true
    }
    #endif

}

struct UserProvisioningPage<Content: View>: View {
    private let title: LocalizedStringKey
    private let onClose: (() -> Void)?
    private let content: Content

    init(_ title: LocalizedStringKey, onClose: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        #if os(tvOS)
        TVSettingsPage(title: Text(title), onClose: onClose) { content }
            .tint(.primary)
        #else
        Form { content }
            #if os(iOS)
            .mobileSettingsForm()
            .navigationBarTitleDisplayMode(.inline)
            #else
            .formStyle(.grouped)
            #endif
            .navigationTitle(title)
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("common.close", systemImage: "xmark", action: onClose)
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.primary)
                    }
                }
            }
        #endif
    }
}

struct UserProvisioningSection<Content: View>: View {
    private let title: LocalizedStringKey?
    private let content: Content

    init(_ title: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        #if os(tvOS)
        TVSettingsGroup(title) { content }
        #else
        Section {
            content
        } header: {
            if let title { Text(title) }
        }
        #endif
    }
}

struct UserProvisioningRow: View {
    let title: LocalizedStringKey
    let icon: String
    let busy: Bool

    init(_ title: LocalizedStringKey, icon: String, busy: Bool = false) {
        self.title = title
        self.icon = icon
        self.busy = busy
    }

    var body: some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer(minLength: 0)
            if busy { ProgressView() }
        }
        .userProvisioningRow()
    }
}

struct UserProvisioningErrorText: View {
    let text: String?

    init(_ text: String?) { self.text = text }

    var body: some View {
        if let text {
            Text(verbatim: text)
                .font(.callout)
                .foregroundStyle(Color.Theme.destructive)
                .fixedSize(horizontal: false, vertical: true)
                .userProvisioningRow()
        }
    }
}

struct NewUserCredentials {
    var username = ""
    var password = ""
    var confirmation = ""
    var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    func isReady(minimum: Int) -> Bool {
        let count = password.utf16.count
        return !trimmedUsername.isEmpty && trimmedUsername.utf16.count <= 64
            && minimum...256 ~= count && password == confirmation
            && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct NewUserFields: View {
    @Binding var credentials: NewUserCredentials
    let minimumPasswordLength: Int

    var body: some View {
        TextField("auth.login.username", text: $credentials.username)
            .verbatimTextEntry()
            .accessibilityIdentifier("profiles.newUser.username")
            .userProvisioningRow()
        SecureField("auth.login.password", text: $credentials.password)
            #if os(iOS)
            .textContentType(.newPassword)
            #endif
            .accessibilityIdentifier("profiles.newUser.password")
            .userProvisioningRow()
        SecureField("profile.userManagement.confirmPassword", text: $credentials.confirmation)
            #if os(iOS)
            .textContentType(.newPassword)
            #endif
            .accessibilityIdentifier("profiles.newUser.confirmation")
            .userProvisioningRow()
        if !credentials.confirmation.isEmpty && credentials.password != credentials.confirmation {
            Text("profile.userManagement.passwordMismatch")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .userProvisioningRow()
        } else if minimumPasswordLength == 8 {
            Text("profile.invitation.passwordLength")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .userProvisioningRow()
        }
    }
}

extension View {
    @ViewBuilder
    func userProvisioningRow() -> some View {
        #if os(tvOS)
        self.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 16)
        #elseif os(iOS)
        self.mobileSettingsRow()
        #else
        self
        #endif
    }
}
