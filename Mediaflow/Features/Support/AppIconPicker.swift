import SwiftUI

extension AppIconChoice {
    var title: String {
        switch self {
        case .standard: String(localized: "appearance.appIcon.standard", defaultValue: "Standard")
        case .firstSnow: String(localized: "appearance.appIcon.firstSnow", defaultValue: "First Snow")
        case .aurora: String(localized: "appearance.appIcon.aurora", defaultValue: "Northern Lights")
        case .peppermint: String(localized: "appearance.appIcon.peppermint", defaultValue: "Candy Cane")
        }
    }

    var preview: Image {
        #if os(tvOS)
        // The same stacks as the Home Screen, including the primary stack in the brand set.
        Image(alternateName ?? "App Icon")
        #elseif os(macOS)
        if let image = SystemAppIcon.image(for: self) {
            Image(nsImage: image)
        } else {
            Image(systemName: "photo")
        }
        #else
        Image((alternateName ?? "MediaflowAppIcon") + "Preview")
        #endif
    }
}

struct AppIconPicker: View {
    let icons: AppIconPreferences
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    #if !os(tvOS)
    @ScaledMetric(relativeTo: .subheadline) private var minimumWidth = 128.0
    #endif

    var body: some View {
        VStack(spacing: 16) {
            #if os(tvOS)
            HStack(alignment: .top, spacing: 10) {
                ForEach(AppIconChoice.allCases) { icon in
                    choice(icon).buttonStyle(SettingsTileButtonStyle())
                }
            }
            #else
            ViewThatFits(in: .horizontal) {
                row(AppIconChoice.allCases).frame(minWidth: 4 * minimumWidth + 36)
                VStack(spacing: 16) {
                    row(AppIconChoice.allCases.prefix(2))
                    row(AppIconChoice.allCases.suffix(2))
                }
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            #endif

            #if os(macOS)
            Text("appearance.appIcon.dock")
                .font(.callout)
                .foregroundStyle(.secondary)
            #endif
            status
        }
        .multilineTextAlignment(.center)
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active { icons.refresh() }
        }
    }

    #if !os(tvOS)
    private func row(_ choices: some RandomAccessCollection<AppIconChoice>) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(choices) { icon in choice(icon).buttonStyle(.plain) }
        }
    }
    #endif

    private func choice(_ icon: AppIconChoice) -> some View {
        let active = icons.applied == icon
        let suggested = !active && icons.preferred == icon
        return Button {
            Task { await icons.choose(icon) }
        } label: {
            VStack(spacing: 10) {
                icon.preview
                    .resizable()
                    .scaledToFit()
                    #if os(tvOS)
                    .frame(width: 190, height: 114)
                    .clipShape(.rect(cornerRadius: 18))
                    #elseif os(iOS)
                    .frame(width: 76, height: 76)
                    .clipShape(.rect(cornerRadius: 17))
                    .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.10)) }
                    #else
                    .frame(width: 90, height: 90)
                    #endif
                    .overlay(alignment: .bottomTrailing) {
                        if icons.changing == icon {
                            ProgressView().padding(4).background(.regularMaterial, in: Circle())
                        } else if active {
                            Image(systemName: "checkmark.circle.fill")
                                #if os(tvOS)
                                .font(.system(size: 34, weight: .medium))
                                #else
                                .font(.title2)
                                #endif
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(colorScheme == .dark ? Color.black : .white, Color.primary)
                                .background(.background, in: Circle().inset(by: -2))
                                .offset(x: 4, y: 4)
                        }
                    }
                    .accessibilityHidden(true)
                Text(icon.title)
                    #if os(tvOS)
                    .font(.caption.weight(.medium))
                    .lineLimit(2, reservesSpace: true)
                    #else
                    .font(.subheadline)
                    #endif
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            #if os(tvOS)
            .padding(.vertical, 16)
            .padding(.horizontal, 6)
            #endif
            .contentShape(Rectangle())
        }
        .disabled(!icons.supportsChanges)
        .accessibilityLabel(Text(icon.title))
        .accessibilityValue(suggested ? Text("appearance.appIcon.saved") : Text(""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("appearance.appIcon.\(icon.id)")
    }

    @ViewBuilder private var status: some View {
        if icons.failed {
            Text("appearance.appIcon.failed")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("appearance.appIcon.failed")
        }
        if !icons.supportsChanges {
            Text("appearance.appIcon.unsupported").font(.callout).foregroundStyle(.secondary)
        }
        if let preferred = icons.preferred, preferred != icons.applied {
            #if os(tvOS)
            // Down from any of the four tiles must reach the same action.
            if icons.supportsChanges {
                Button {
                    Task { await icons.choose(preferred) }
                } label: {
                    HStack(spacing: 20) {
                        savedIconLabel(preferred)
                        Spacer()
                        Text("appearance.appIcon.apply").foregroundStyle(.primary)
                    }
                    .padding(20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SettingsTileButtonStyle())
                .accessibilityIdentifier("appearance.appIcon.apply")
            } else {
                savedIconLabel(preferred)
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { suggestion(preferred) }.fixedSize()
                VStack(spacing: 8) { suggestion(preferred) }
            }
            #endif
        } else if icons.preferredID != nil && icons.preferred == nil {
            Text("appearance.appIcon.update").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func savedIconLabel(_ icon: AppIconChoice) -> some View {
        Text(String(localized: "appearance.appIcon.preference \(icon.title)"))
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    #if !os(tvOS)
    @ViewBuilder private func suggestion(_ icon: AppIconChoice) -> some View {
        savedIconLabel(icon)
        if icons.supportsChanges {
            Button {
                Task { await icons.choose(icon) }
            } label: {
                Text("appearance.appIcon.apply")
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.bordered)
            .accessibilityValue(Text(icon.title))
            .accessibilityIdentifier("appearance.appIcon.apply")
        }
    }
    #endif
}
