import SwiftUI

struct MobileQuickConnectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @FocusState private var isEditing: Bool
    @State private var authorization = QuickConnectAuthorization()

    var body: some View {
        ScrollView {
            VStack(spacing: 25) {
                Text("auth.quickConnect.title")
                    .font(.title3.bold())
                    .frame(minHeight: 44)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.headline)
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.close"))
                    }

                codeField

                Text("settings.mobile.quickConnect.instructions")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if authorization.authorized {
                    Label("settings.mobile.quickConnect.success", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if let failure = authorization.failure {
                    Text(failure).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }

                Button { Task { await authorize() } } label: {
                    Group {
                        if authorization.isSubmitting {
                            ProgressView()
                        } else {
                            Text("settings.mobile.quickConnect.authorize").font(.headline)
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!authorization.canSubmit)
                .opacity(authorization.code.count == 6 && !authorization.authorized ? 1 : 0.52)
            }
            .padding(20)
            .frame(maxWidth: 410)
            .frame(maxWidth: .infinity)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(.ultraThinMaterial)
        .presentationDragIndicator(.visible)
    }

    private var codeField: some View {
        @Bindable var authorization = authorization
        let digits = Array(authorization.code)
        return HStack(spacing: 8) {
            ForEach(0..<6) { index in
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(index == digits.count && isEditing ? Color.primary : Color.secondary.opacity(0.35))
                    .overlay {
                        if digits.indices.contains(index) {
                            Text(String(digits[index])).font(.title2.monospacedDigit().weight(.semibold))
                        }
                    }
                    .frame(maxWidth: 50)
                    .frame(height: 52)
            }
        }
        .accessibilityHidden(true)
        .overlay {
            TextField("", text: $authorization.code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .foregroundStyle(.clear)
                .tint(.clear)
                .focused($isEditing)
                .accessibilityLabel(Text("settings.mobile.quickConnect.code"))
                .accessibilityIdentifier("mobile.quickConnect.code")
                .disabled(authorization.isSubmitting || authorization.authorized)
        }
        .onChange(of: authorization.code) {
            authorization.normalizeCode()
            if authorization.code.count == 6 { isEditing = false }
        }
    }

    private func authorize() async {
        isEditing = false
        await authorization.authorize(in: dependencies)
    }
}
