import SwiftUI

enum ArtworkGlassStyle: Equatable {
    case labeled, play, icon
}

extension Glass {
    static var titleDetailDark: Glass { .regular.tint(.black.opacity(0.58)) }
}

#if os(tvOS)
/// The foreground and surface change together. A selected star, a menu left
/// active in the player, or a destructive action keeps its resting colors.
struct TVIconButtonPalette: Equatable {
    let foreground: Color
    let fill: Color?

    init(isFocused: Bool, color: Color = .primary, fill: Color? = nil) {
        self.foreground = isFocused ? .black : color
        self.fill = isFocused ? .white : fill
    }
}

extension View {
    /// Apply to the symbol inside the button so it reads the button's own focus.
    /// The player draws its cursor itself and supplies that focus explicitly.
    func tvIconButtonFace(diameter: CGFloat? = nil, color: Color = .primary,
                          glass: Glass = .regular, fill: Color? = nil,
                          isFocused: Bool? = nil, response: FocusResponse = .pill.flat) -> some View {
        modifier(TVIconButtonFace(diameter: diameter, color: color, glass: glass, fill: fill,
                                  explicitFocus: isFocused, response: response))
    }

    func tvIconButtonStyle() -> some View {
        buttonStyle(BareButtonStyle()).focusEffectDisabled()
    }
}

private struct TVIconButtonFace: ViewModifier {
    let diameter: CGFloat?
    let color: Color
    let glass: Glass
    let fill: Color?
    let explicitFocus: Bool?
    let response: FocusResponse
    @Environment(\.isFocused) private var hasFocus

    func body(content: Content) -> some View {
        let focused = explicitFocus ?? hasFocus
        let palette = TVIconButtonPalette(isFocused: focused, color: color, fill: fill)
        content
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(palette.foreground)
            .frame(width: diameter, height: diameter)
            .background(Capsule().fill(palette.fill ?? .clear))
            .glassEffect(palette.fill == nil ? glass : .identity, in: .capsule)
            .contentShape(.capsule)
            // Only scale interpolates. A fading white glyph on a whitening
            // surface would disappear momentarily during a fast focus change.
            .transaction(value: focused) { $0.animation = nil }
            .focusResponse(response, isFocused: focused)
    }
}
#endif

extension View {
    func foregroundOnAccent() -> some View {
        modifier(AccentForeground())
    }
}

private struct AccentForeground: ViewModifier {
    @Environment(\.appearanceTheme) private var appearanceTheme

    func body(content: Content) -> some View {
        content.foregroundStyle(appearanceTheme.palette.foreground.color)
    }
}

#if !os(tvOS)
extension View {
    func catalogArtworkGlass(_ shape: ButtonBorderShape = .capsule, size: ControlSize = .regular) -> some View {
        buttonStyle(.glass)
            .buttonBorderShape(shape)
            .controlSize(size)
            .environment(\.colorScheme, .dark)
    }
}
#endif

#if os(iOS)
extension View {
    func detailArtworkGlass() -> some View {
        buttonStyle(CapsuleGlassButtonStyle())
            .environment(\.colorScheme, .dark)
    }
}

struct CapsuleGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .glassEffect(.regular.interactive(), in: .capsule)
            .contentShape(.capsule)
    }
}
#endif

struct GlassActionButton: View {
    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.titleDetailActionSelection) private var finishDetailAction
    @Environment(\.titleDetailActionGlass) private var detailActionGlass

    let title: LocalizedStringKey
    let systemImage: String
    var isProminent: Bool = false
    /// Prominent variant wears destructive red instead of accent; non-prominent destructive stays neutral grey (role still applied for VoiceOver).
    var isDestructive: Bool = false
    /// Inline secondary label (e.g. resume "S1E5 · 12:34"); caption + 0.75 opacity so it reads as metadata, not a competing title.
    var subtitle: String? = nil
    /// 0…1 progress overlay behind the label (resume tile, accent fill); nil suppresses it.
    var progressFraction: Double? = nil
    /// Replaces the label with a spinner while the host resolves the play target (e.g. series play waits on getNextUp); quieter than flipping the title mid-render.
    var isLoading: Bool = false
    /// A disabled button leaves the focus engine, so on tvOS the row's auto-focus lands on the next button instead and a `@FocusState` push at that button is silently dropped. Set false where the button must keep focus through its loading spell; the host then has to make a press during loading meaningful.
    var disablesWhileLoading: Bool = true
    /// Keeps the label out of the row's icon-only collapse, for an action whose label IS its
    /// information where no focus exists to reveal it (the version button on a touch screen).
    var alwaysShowsLabel: Bool = false
    var usesNeutralFill: Bool = false
    var artworkGlass: ArtworkGlassStyle? = nil
    /// Alternate text centered with its symbol inside the button's original bounds.
    var replacementLabel: String? = nil
    var symbolColor: Color? = nil
    let action: () -> Void

    /// When set via `.collapsesActionButtonLabel(true)`, secondary buttons collapse to an icon-only pill revealing the title on focus, so a crowded row (Bluey: 8 actions) fits.
    @Environment(\.collapsesActionButtonLabel) private var collapsesLabel

    /// Prominent actions pair their foreground with the actual fill. Destructive and secondary
    /// actions have their own surfaces.
    private var contentColor: Color {
        guard isProminent, !isDestructive else { return .white }
        if usesNeutralFill { return .black }
        return appearanceTheme.palette.foreground.color
    }

    var body: some View {
        if let finishDetailAction {
            Button(role: isDestructive ? .destructive : nil) {
                finishDetailAction()
                action()
            } label: {
                HStack(spacing: 10) {
                    actionSymbol(color: .primary).frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.subheadline)
                        if let subtitle, !subtitle.isEmpty {
                            Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .replacingActionLabel(with: replacementLabel, font: .subheadline.weight(.medium),
                                      horizontalInset: 10, symbol: actionSymbol(color: .primary))
                .contentShape(.rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(isLoading && disablesWhileLoading)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(verbatim: replacementLabel ?? ""), isEnabled: replacementLabel?.isEmpty == false)
        } else {
            actionPill
        }
    }

    private func actionSymbol(color: Color) -> GlassActionSymbol {
        GlassActionSymbol(name: systemImage, isLoading: isLoading, color: symbolColor ?? color)
    }

    @ViewBuilder
    private var actionPill: some View {
        #if !os(tvOS)
        if let artworkGlass {
            let button = Button(role: isDestructive ? .destructive : nil, action: action) {
                artworkLabel(for: artworkGlass)
            }
                .foregroundStyle(.white)
                .disabled(isLoading && disablesWhileLoading)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: replacementLabel ?? ""), isEnabled: replacementLabel?.isEmpty == false)
            #if os(iOS)
            if artworkGlass == .labeled {
                button.catalogArtworkGlass()
            } else {
                button.detailArtworkGlass()
            }
            #else
            button.catalogArtworkGlass(artworkGlass == .icon ? .circle : .capsule)
            #endif
        } else {
            glassPill
        }
        #else
        glassPill
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder
    private func artworkLabel(for style: ArtworkGlassStyle) -> some View {
        if style == .icon {
            #if os(iOS)
            let diameter = TitleDetailCircle.actionDiameter
            #else
            let diameter: CGFloat = 24
            #endif
            if isLoading {
                ProgressView().frame(width: diameter, height: diameter)
            } else {
                TitleDetailCircle(symbol: systemImage, diameter: diameter, symbolColor: symbolColor)
            }
        } else {
            #if os(iOS)
            if style == .play {
                detailArtworkLabel
            } else {
                catalogArtworkLabel
            }
            #else
            catalogArtworkLabel
            #endif
        }
    }

    private var catalogArtworkLabel: some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                actionSymbol(color: .white)
                HStack(spacing: 8) {
                    Text(title).lineLimit(1).minimumScaleFactor(0.75)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle).font(.caption).lineLimit(1)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            .replacingActionLabel(with: replacementLabel, font: .headline, spacing: 8,
                                  symbol: actionSymbol(color: .white))
            if let progressFraction {
                ProgressView(value: progressFraction)
                    .tint(.white).controlSize(.mini)
            }
        }
        .font(.headline)
        .padding(.horizontal, 6)
    }
    #endif

    #if os(iOS)
    private var detailArtworkLabel: some View {
        HStack(spacing: 10) {
            actionSymbol(color: .white).font(.body)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.caption).monospacedDigit().lineLimit(1)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .replacingActionLabel(with: replacementLabel, horizontalInset: 10, symbol: actionSymbol(color: .white))
        .overlay(alignment: .bottom) {
            if let progressFraction {
                ProgressView(value: progressFraction)
                    .tint(.white).controlSize(.mini)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 5)
                    .allowsHitTesting(false)
            }
        }
    }
    #endif

    private var glassPill: some View {
        let glass = artworkGlass ?? detailActionGlass
        // Collection playback can have no artwork style, while some .play
        // surfaces actually open Info. Keep the playback role explicit.
        let isPlayback = isProminent && systemImage == "play.fill" && !isDestructive
        let isIconAction = (collapsesLabel || glass == .icon) && !alwaysShowsLabel && !isProminent
        return Button(role: isDestructive ? .destructive : nil) {
            action()
        } label: {
            GlassActionButtonLabel(
                title: title,
                systemImage: systemImage,
                subtitle: subtitle,
                replacementLabel: replacementLabel,
                isProminent: isProminent,
                isLoading: isLoading,
                collapsesLabel: isIconAction,
                isPlayback: isPlayback,
                contentColor: contentColor,
                symbolColor: symbolColor
            )
        }
        .buttonStyle(GlassButtonStyle(
            isProminent: isProminent,
            isDestructive: isDestructive,
            progressFraction: progressFraction,
            contentColor: contentColor,
            fillColor: usesNeutralFill ? .white : nil,
            artworkGlass: glass,
            isIconAction: isIconAction,
            isPlayback: isPlayback
        ))
        #if os(tvOS)
        .focusEffectDisabled(isIconAction || isPlayback)
        #endif
        .disabled(isLoading && disablesWhileLoading)
        // Keep the title for VoiceOver even when the visible label collapses to an icon-only pill.
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: replacementLabel ?? ""), isEnabled: replacementLabel?.isEmpty == false)
    }
}

private struct GlassActionSymbol: View {
    let name: String
    let isLoading: Bool
    let color: Color

    var body: some View {
        if isLoading {
            ProgressView().controlSize(.small)
                #if os(tvOS)
                .tint(color)
                #endif
        } else {
            Image(systemName: name)
                .foregroundStyle(color)
                #if os(tvOS)
                .transaction(value: color) { $0.animation = nil }
                #endif
        }
    }
}

private extension View {
    @ViewBuilder
    func replacingActionLabel(with label: String?, font: Font = .body.weight(.medium),
                              spacing: CGFloat = 10, horizontalInset: CGFloat = 0,
                              symbol: GlassActionSymbol) -> some View {
        if let label {
            hidden().overlay {
                HStack(spacing: spacing) {
                    symbol
                    if !label.isEmpty {
                        Text(verbatim: label)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                }
                .font(font)
                .padding(.horizontal, horizontalInset)
            }
        } else {
            self
        }
    }
}

/// Own view so it can read `@Environment(\.isFocused)` from inside the button's subtree (same value GlassButtonStyle keys its ring off).
private struct GlassActionButtonLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let subtitle: String?
    let replacementLabel: String?
    let isProminent: Bool
    let isLoading: Bool
    let collapsesLabel: Bool
    let isPlayback: Bool
    let contentColor: Color
    let symbolColor: Color?

    @Environment(\.isFocused) private var isFocused
    /// Measured intrinsic width of the trailing title/subtitle (leading gap baked in); the visible copy animates its frame 0→this so text fades in step with the growing width.
    @State private var labelWidth: CGFloat = 0

    /// Ceiling for the trailing subtitle. Resume stamps are a handful of digits, but the version
    /// button carries a label the SERVER writes (a media source name is a file name), and the tvOS
    /// action row is a plain HStack of fixed-size pills: it cannot scroll, wrap or compress, so an
    /// unbounded label walks the row off the screen. Measured in DetailActionRowWidthTests: a scene
    /// release name took the row to 2421 pt of the 1820 the title-safe width allows; at this ceiling
    /// it stays around 1440 (upstream #139).
    private static var subtitleCeiling: CGFloat {
        #if os(tvOS)
        500
        #else
        240
        #endif
    }

    /// Prominent buttons always show the title; secondary ones only when the row hasn't opted into collapsing, or while focused.
    private var showsLabel: Bool {
        !collapsesLabel || isProminent || isFocused
    }

    /// Falls back to `nil` (intrinsic) before measurement so the auto-focused Play button doesn't flash open from zero width.
    private var labelFrameWidth: CGFloat? {
        guard showsLabel else { return 0 }
        return labelWidth > 0 ? labelWidth : nil
    }

    private var symbol: GlassActionSymbol {
        GlassActionSymbol(name: systemImage, isLoading: isLoading, color: resolved(symbolColor ?? contentColor))
    }

    private func resolved(_ color: Color) -> Color {
        #if os(tvOS)
        TVIconButtonPalette(isFocused: isFocused && (collapsesLabel || isPlayback),
                            color: isPlayback ? .white : color).foreground
        #else
        color
        #endif
    }

    /// Collapsible trailing content (title + optional subtitle); leading-glyph gap baked in so the measured width accounts for it.
    ///
    /// Baseline-aligned, not centred: the subtitle is two text styles smaller, and centring two
    /// boxes of different height puts the smaller one's baseline above the larger one's, which on
    /// the resume tile reads as the episode label floating.
    private var labelInner: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.callout)
                .fontWeight(.medium)
                .lineLimit(1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(resolved(contentColor).opacity(0.75))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: Self.subtitleCeiling, alignment: .leading)
            }
        }
        .padding(.leading, 10)
        .fixedSize()
    }

    var body: some View {
        HStack(spacing: 0) {
            symbol.font(.body)

            labelInner
                .frame(width: labelFrameWidth, alignment: .leading)
                .opacity(showsLabel ? 1 : 0)
                .clipped()
        }
        // Tighter padding for icon-only pills so they read as compact circles, not wide capsules.
        .padding(.horizontal, showsLabel ? 24 : 18)
        .padding(.vertical, 12)
        .fixedSize(horizontal: true, vertical: false)
        .replacingActionLabel(with: showsLabel ? replacementLabel : nil, horizontalInset: 10, symbol: symbol)
        // Hidden full-size copy in a background (never stretches its primary) measures the true intrinsic width even while the visible copy is clipped to zero.
        .background(alignment: .leading) {
            labelInner
                .hidden()
                .background(GeometryReader { geo in
                    Color.clear.preference(
                        key: ActionLabelWidthKey.self, value: geo.size.width
                    )
                })
        }
        .onPreferenceChange(ActionLabelWidthKey.self) { labelWidth = $0 }
        // Width reveal + padding shift are animated by the row's shared transaction (CollapsingActionRowModifier) so all siblings interpolate together; no per-button animation here.
    }
}

private struct ActionLabelWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}



/// Applies the pill lift against the control's measured width, because the distance a scale moves
/// an edge depends on the width it is applied to. `scaleEffect` is a render-time transform, so the
/// measurement it feeds is the layout width and cannot chase its own tail.
private struct CappedPillLift: ViewModifier {
    let isFocused: Bool
    let isPressed: Bool
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: PillWidthKey.self, value: geo.size.width)
                }
            )
            .onPreferenceChange(PillWidthKey.self) { width = $0 }
            .focusResponse(
                .pill.capped(toLift: GlassButtonStyle.liftCeiling, width: width),
                isFocused: isFocused,
                isPressed: isPressed,
                pressedScale: 0.95
            )
    }
}

private struct PillWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Collapse opt-in environment

private struct CollapsesActionButtonLabelKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether secondary buttons in this subtree collapse to icon-only, revealing the title on focus; default false keeps always-labelled (sheets, one-offs).
    var collapsesActionButtonLabel: Bool {
        get { self[CollapsesActionButtonLabelKey.self] }
        set { self[CollapsesActionButtonLabelKey.self] = newValue }
    }
}

extension View {
    /// Opt this row into icon-only secondary buttons and animate its reflow on focus change.
    func collapsesActionButtonLabel(_ collapses: Bool = true) -> some View {
        modifier(CollapsingActionRowModifier(collapses: collapses))
    }
}

/// Forces a shared spring onto every transaction in the row so focus change + label reveal + all sibling shifts interpolate in one pass. `.transaction` (not preference-keyed `.animation(value:)`, which lagged a frame and let distant buttons snap) rides the focus change so the row reflows as a unit.
private struct CollapsingActionRowModifier: ViewModifier {
    let collapses: Bool
    /// Gates the forced animation off until the row has settled in. The transaction otherwise animates the row's FIRST layout too, which during a fullScreenCover present interpolated the buttons from their initial frame and read as a "fly in from the top". After settling, focus-change reflows animate as before.
    @State private var settled = false

    func body(content: Content) -> some View {
        content
            .environment(\.collapsesActionButtonLabel, collapses)
            .transaction { txn in
                txn.animation = settled ? .smooth(duration: 0.32) : nil
            }
            .onAppear {
                deferOnMain(by: 0.35) { settled = true }
            }
    }
}

struct GlassButtonStyle: ButtonStyle {
    var isProminent: Bool = false
    /// With `isProminent`, makes the fill destructive red; non-prominent destructive stays grey (parent Button's role handles VoiceOver).
    var isDestructive: Bool = false
    /// 0…1 resume progress, drawn as the filled part of the pill itself; ignored when nil.
    var progressFraction: Double? = nil
    /// What the label, the glyph and the progress bar are painted in. Derived by the button from
    /// the accent, so this style never has to know which accent is in play.
    var contentColor: Color = .white
    var fillColor: Color? = nil
    var artworkGlass: ArtworkGlassStyle? = nil
    var isIconAction = false
    var isPlayback = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearanceTheme) private var appearanceTheme

    private var usesScaleOnlyForFocus: Bool {
        #if os(tvOS)
        artworkGlass != nil || isPlayback
        #else
        false
        #endif
    }

    private var usesDarkArtworkGlass: Bool { usesScaleOnlyForFocus && (!isProminent || isPlayback) }

    /// The fill the label's contrast was measured against (upstream #113). Named so the test can
    /// composite the same values instead of copying two literals that would drift.
    static let restingFillOpacity: Double = 0.7
    static let focusedFillOpacity: Double = 0.9
    /// The watched part of a resume pill: the accent with nothing behind it. A third ground the
    /// label has to survive (upstream #146 round 3), so the contrast suite composites it too.
    static let watchedFillOpacity: Double = 1.0

    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        let focusedIcon = (isIconAction || isPlayback) && isFocused
        let foreground = TVIconButtonPalette(isFocused: focusedIcon,
                                             color: isPlayback ? .white : contentColor).foreground
        #else
        let focusedIcon = false
        let foreground = contentColor
        #endif
        return configuration.label
            .foregroundStyle(foreground)
            .background {
                if focusedIcon {
                    Capsule().fill(.white).transition(.identity)
                } else if usesDarkArtworkGlass {
                    Color.clear.glassEffect(.titleDetailDark, in: .capsule)
                } else {
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(backgroundFill)

                        if let fraction = progressFraction, fraction > 0 {
                            watchedPortion(fraction)
                        }
                    }
                }
            }
            // A resting edge on the secondary pills, which have no fill strong enough to draw one
            // for them. They float over a detail page's artwork, where an unfocused row of flat
            // 0.1 white reads as smudges rather than as controls (upstream #146 round 3, reported on
            // a television and an iPad). The prominent pill needs none: its accent IS the edge.
            //
            // `hairline` rather than `panelEdge` because of what is BEHIND it. The quiet edge is for
            // a panel whose ground the app draws; these sit on whatever the scraper found, so the
            // failure case is a dark pill on a dark frame, which is the case hairline is bright for.
            .overlay {
                if !isProminent && !usesDarkArtworkGlass && !focusedIcon {
                    Capsule().strokeBorder(Color.Theme.hairline, lineWidth: 1)
                }
            }
            .focusStroke(Capsule(), isFocused: isFocused && !usesScaleOnlyForFocus && !focusedIcon)
            // The role's curve matches the label-reveal spring here, so scale, border and
            // icon->label expansion move together. Capped, and therefore measured: see liftCeiling.
            .modifier(CappedPillLift(isFocused: isFocused, isPressed: configuration.isPressed))
    }

    /// How far a pill may grow on one side when focus lifts it. `DetailActionRow` sets its buttons
    /// `spacing` apart, so a lift wider than that puts the focused control over its neighbour, and
    /// with a server-written label on one of them (upstream #139) no fixed scale can promise that.
    ///
    /// It used to be 14, two points under the row's 16, which is as much as the row can physically
    /// afford. Physically affording it is not the same as looking right (upstream #146 round 2,
    /// reported on a device): at 14 the focused Play button hangs 14 pt past the page's left margin,
    /// where the logo, the panel and every heading below line up, and the gap to its neighbour drops
    /// from 16 pt to 2. Worse, how much it drops depends on the pill: the cap only binds on the wide
    /// ones, so an icon pill ate 3 pt of the gap and Play ate 14, which is the "spacing is not
    /// consistent" in the report.
    ///
    /// At 4 the cap binds on every pill in the row that carries a label, so the lift is a DISTANCE
    /// rather than a percentage and the gap it leaves is the same 12 pt whichever control has focus.
    /// The gesture itself is carried by the ring and the fill either way; the scale is the smallest
    /// of the three. `DetailActionRowFocusLiftTests` holds the numbers together.
    static let liftCeiling: CGFloat = 4

    /// The watched part of the pill, drawn as the pill's own fill at full strength (upstream #146
    /// round 3). The bar this replaces was two rows of content in a one-row control: it reserved
    /// `barHeight + barGap` out of the label's block and lifted the label by half of that, so the
    /// one pill on the page that carries a meter sat its text 7 pt above every sibling's.
    ///
    /// An accent capsule filling the tile from the leading edge WAS tried once and went back out,
    /// because it put half the label on the accent and half on grey and no single label colour was
    /// right. The difference now is that both sides of the seam are the same hue at two levels, so
    /// the label never crosses a colour, and the levels are measured rather than picked: the derived
    /// foreground clears 3:1 on the composited fill from alpha 0.60 upwards (amber on black is the
    /// binding case), and this runs 0.70 to 1.00, inside that band on both sides.
    ///
    /// The unwatched part holds `restingFillOpacity` even under focus, which is the one place the
    /// prominent fill ignores focus. Otherwise the step would be 0.90 against 1.00 exactly when it
    /// matters: Play is auto-focused, so focused IS the page's resting state on tvOS.
    private func watchedPortion(_ fraction: Double) -> some View {
        GeometryReader { geo in
            Rectangle()
                .fill(isDestructive
                      ? AnyShapeStyle(Color.Theme.destructive.opacity(Self.watchedFillOpacity))
                      : accentFill(opacity: Self.watchedFillOpacity))
                .frame(width: geo.size.width * CGFloat(min(1, max(0, fraction))))
                .frame(maxHeight: .infinity, alignment: .leading)
        }
        .clipShape(Capsule())
    }

    private var backgroundFill: AnyShapeStyle {
        if isProminent {
            // A pill carrying progress keeps the resting level on its unwatched part whatever focus
            // does, so the step stays the same size on the state the page actually rests in.
            let carriesProgress = (progressFraction ?? 0) > 0
            let alpha = (isFocused && !carriesProgress && !usesScaleOnlyForFocus)
                ? Self.focusedFillOpacity : Self.restingFillOpacity
            if isDestructive {
                return AnyShapeStyle(Color.Theme.destructive.opacity(alpha))
            }
            return accentFill(opacity: alpha)
        }
        // The tint arrives on focus as the ring, so this pair is the token set for a control whose
        // lift comes from the COLOUR: a brighter resting ground, a small step under focus. It used
        // to be a bare 0.1/0.2 white, which is both a wider step than the system asks for and the
        // literal the theme tokens exist to replace.
        return AnyShapeStyle(isFocused ? Color.Theme.focusFill : Color.Theme.restFillStrong)
    }

    private func accentFill(opacity: Double) -> AnyShapeStyle {
        AnyShapeStyle((fillColor ?? appearanceTheme.palette.control.color).opacity(opacity))
    }
}
