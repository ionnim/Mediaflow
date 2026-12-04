import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct TitleDetailPage<Title: View, Actions: View, Metadata: View, Sections: View>: View {
    let backdrop: URL?
    var portraitBackdrop: URL? = nil
    var poster: URL? = nil
    var fitsWidePortraitArtwork = false
    let genres: [String]
    let certification: String?
    let synopsis: String?
    var synopsisIsPending = false
    var spoilerItem: JellyfinItem? = nil
    var heroID: String? = nil
    var onMore: (() -> Void)? = nil
    @ViewBuilder let title: () -> Title
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let metadata: () -> Metadata
    @ViewBuilder let sections: () -> Sections

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #if os(iOS)
    @Environment(\.colorScheme) private var colorScheme
    #endif

    private var portrait: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact && verticalSizeClass != .compact
        #else
        false
        #endif
    }

    private var inset: CGFloat { LayoutMetrics.current(horizontalSizeClass).rowInset }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero(width: geometry.size.width, topInset: geometry.safeAreaInsets.top)
                        .id(heroID)
                    Divider()
                    VStack(alignment: .leading, spacing: 28) { sections() }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, portrait ? 14 : 18)
                        .padding(.bottom, 22)
                        .padding(.bottom, 24)
                }
            }
            .scrollIndicators(.hidden)
            #if os(iOS)
            .scrollEdgeEffectHidden(true, for: .top)
            #endif
            .ignoresSafeArea(.container, edges: .top)
            #if !os(tvOS)
            .overlayPreferenceValue(TitleDetailMenuPreference.self) { menu in
                if let menu {
                    TitleDetailMenuOverlay(menu: menu, safeViewport: geometry.frame(in: .global))
                }
            }
            #endif
        }
        .background { pageBackground.ignoresSafeArea() }
        #if !os(iOS)
        .environment(\.colorScheme, .dark)
        #endif
    }

    private func hero(width: CGFloat, topInset: CGFloat) -> some View {
        let alignment: HorizontalAlignment = portrait ? .center : .leading
        let columnWidth = portrait ? width - inset * 2 : min(width * 0.53, 760)
        let minimumHeight = width * (portrait ? 1.42 : 0.365)

        return VStack(alignment: alignment, spacing: portrait ? 12 : 14) {
            title()
                .environment(\.colorScheme, .dark)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("title-detail.heading")

            if !genres.isEmpty || certification != nil {
                HStack(spacing: 7) {
                    if !genres.isEmpty {
                        Text(verbatim: genres.prefix(portrait ? 3 : 5).joined(separator: " · "))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    if let certification, !certification.isEmpty {
                        Text(verbatim: certification).metadataBox()
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
            }

            if portrait { actions() }

            if let onMore {
                DetailHeroSynopsis(text: synopsis, isPending: synopsisIsPending, spoilerItem: spoilerItem, onTap: onMore)
                    .environment(\.colorScheme, .dark)
            }

            metadata()
                .environment(\.colorScheme, .dark)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !portrait { actions() }
        }
        .frame(width: max(1, columnWidth), alignment: portrait ? .center : .leading)
        .padding(.horizontal, inset)
        .padding(.top, topInset + 24)
        .padding(.bottom, portrait ? 21 : 26)
        .frame(maxWidth: .infinity, minHeight: minimumHeight,
               alignment: portrait ? .bottom : .bottomLeading)
        .background { heroArtwork }
    }

    private var heroArtwork: some View {
        GeometryReader { geometry in
            let first = (portrait ? portraitBackdrop ?? backdrop : backdrop) ?? poster
            let fallback = first == poster ? backdrop : poster
            #if os(iOS)
            let darkPage = colorScheme == .dark
            #else
            let darkPage = false
            #endif
            AsyncCachedImage(url: first, fallbackURL: fallback) { image, size in
                let fill = image.resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                if portrait, fitsWidePortraitArtwork, size.width > 2 * size.height {
                    fill.blur(radius: 24, opaque: true)
                        .overlay {
                            image.resizable().scaledToFit()
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                        .clipped()
                } else {
                    fill
                }
            } placeholder: {
                darkPage ? pageBackground : Color(white: 0.12)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .overlay {
                if !portrait {
                    LinearGradient(stops: [
                        .init(color: darkPage ? pageBackground : Color(white: 0.05), location: 0),
                        .init(color: .black.opacity(0.86), location: 0.27),
                        .init(color: .clear, location: 0.78)
                    ], startPoint: .leading, endPoint: .trailing)
                }
            }
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.28), location: 0),
                    .init(color: .clear, location: 0.23),
                    .init(color: .black.opacity(portrait ? 0.08 : 0.16), location: 0.52),
                    .init(color: .black.opacity(portrait ? 0.78 : 0.55), location: 0.85),
                    .init(color: .black, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct TitleDetailName: View {
    let name: String

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        Text(verbatim: name)
            .font(.system(size: titleSize, weight: .bold))
            .tracking(-0.7)
            .multilineTextAlignment(portrait ? .center : .leading)
            .lineLimit(3)
            .minimumScaleFactor(0.6)
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 9, y: 2)
    }

    private var portrait: Bool {
        #if os(iOS)
        sizeClass == .compact && verticalSizeClass != .compact
        #else
        false
        #endif
    }

    private var titleSize: CGFloat {
        #if os(tvOS)
        76
        #else
        sizeClass == .compact ? 44 : 56
        #endif
    }
}

struct TitleDetailActions<Primary: View, Secondary: View, Trailing: View>: View {
    var centered = false
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary
    @ViewBuilder let trailing: () -> Trailing

    @State private var isExpanded = false

    var body: some View {
        #if os(tvOS)
        VStack(alignment: centered ? .center : .leading, spacing: isExpanded ? 12 : 0) {
            controls
            FlowLayout(alignment: centered ? .center : .leading, spacing: 10) {
                secondary()
            }
            .padding(isExpanded ? 12 : 0)
            .background(.regularMaterial, in: .rect(cornerRadius: 18))
            .frame(height: isExpanded ? nil : 0)
            .clipped()
            .opacity(isExpanded ? 1 : 0)
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
            .focusSuppressed(!isExpanded)
        }
        #else
        controls
        #endif
    }

    private var controls: some View {
        HStack(spacing: 10) {
            primary()
            Button { setExpanded(!isExpanded) } label: {
                TitleDetailCircle(symbol: isExpanded ? "minus" : "plus", diameter: TitleDetailCircle.actionDiameter)
            }
            #if os(tvOS)
            .buttonStyle(.plain)
            #else
            #if os(iOS)
            .detailArtworkGlass()
            #else
            .catalogArtworkGlass(.circle)
            #endif
            .anchorPreference(key: TitleDetailMenuPreference.self, value: .bounds) { bounds in
                TitleDetailMenu(buttonBounds: bounds, isPresented: isExpanded,
                                content: AnyView(secondary()), close: { setExpanded(false) })
            }
            #endif
            .accessibilityLabel(Text("detail.title.actions"))
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
            trailing()
        }
    }

    private func setExpanded(_ expanded: Bool) {
        withAnimation(.snappy(duration: 0.24)) {
            isExpanded = expanded
        }
    }
}

#if !os(tvOS)
private struct TitleDetailMenu {
    let buttonBounds: Anchor<CGRect>
    let isPresented: Bool
    let content: AnyView
    let close: () -> Void
}

private struct TitleDetailMenuPreference: PreferenceKey {
    static var defaultValue: TitleDetailMenu? { nil }

    static func reduce(value: inout TitleDetailMenu?, nextValue: () -> TitleDetailMenu?) {
        value = nextValue() ?? value
    }
}

private struct TitleDetailMenuOverlay: View {
    let menu: TitleDetailMenu
    let safeViewport: CGRect
    @State private var openingFrame: CGRect?

    var body: some View {
        GeometryReader { geometry in
            let canvas = geometry.frame(in: .global)
            let intersection = safeViewport.intersection(canvas)
            let available = (intersection.isEmpty ? canvas : intersection).insetBy(dx: 12, dy: 8)
            let bounds = available.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
            let buttonFrame = geometry[menu.buttonBounds]
            let anchor = openingFrame?.offsetBy(dx: -canvas.minX, dy: -canvas.minY) ?? buttonFrame
            let usesTwoColumns = bounds.height < 390 && bounds.width >= 460
            let width = max(1, min(usesTwoColumns ? 576 : 288, bounds.width))
            TitleDetailMenuPlacement(viewport: bounds, button: anchor, width: width) {
                panel(usesTwoColumns: usesTwoColumns)
            }
            .onChange(of: menu.isPresented, initial: true) { _, isPresented in
                if isPresented { openingFrame = buttonFrame.offsetBy(dx: canvas.minX, dy: canvas.minY) }
            }
        }
    }

    private func panel(usesTwoColumns: Bool) -> some View {
        Group {
            if usesTwoColumns {
                LazyVGrid(columns: [.init(.flexible(), spacing: 4), .init(.flexible())], spacing: 2) {
                    menu.content
                }
            } else {
                VStack(alignment: .leading, spacing: 2) { menu.content }
            }
        }
        .environment(\.titleDetailActionSelection, menu.close)
        .padding(7)
        .glassEffect(.regular.tint(.black.opacity(0.32)), in: .rect(cornerRadius: 24))
        .contentShape(Rectangle())
        .environment(\.colorScheme, .dark)
        .onTapGesture(perform: menu.close)
        .background {
            if menu.isPresented { TitleDetailMenuOutsideTap(action: menu.close) }
        }
        .opacity(menu.isPresented ? 1 : 0)
        .allowsHitTesting(menu.isPresented)
        .accessibilityHidden(!menu.isPresented)
        .focusSuppressed(!menu.isPresented)
        .accessibilityAction(.escape, menu.close)
    }
}

#if os(iOS)
/// Observe taps in the menu's window while leaving the scroll view's pan gesture available.
private struct TitleDetailMenuOutsideTap: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> Observer {
        let view = Observer()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Observer, context: Context) { view.action = action }

    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: UIView, UIGestureRecognizerDelegate {
        var action: (() -> Void)?
        private weak var observedWindow: UIWindow?
        private lazy var tap: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(dismissMenu))
            gesture.delaysTouchesBegan = true
            gesture.delegate = self
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            window.addGestureRecognizer(tap)
            observedWindow = window
        }

        func detach() {
            observedWindow?.removeGestureRecognizer(tap)
            observedWindow = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            !(otherGestureRecognizer is UIPanGestureRecognizer)
        }

        @objc private func dismissMenu() { action?() }
    }
}
#elseif os(macOS)
private struct TitleDetailMenuOutsideTap: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) { view.action = action }

    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, event.window === window,
                      !bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
                action?()
                return nil
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif

private struct TitleDetailMenuPlacement: Layout {
    let viewport: CGRect
    let button: CGRect
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let panelSize = ProposedViewSize(width: width, height: nil)
        let height = content.sizeThatFits(panelSize).height
        let left = min(max(button.maxX - width, viewport.minX), viewport.maxX - width)
        let top = max(viewport.minY, min(button.minY - height - 6, viewport.maxY - height))
        content.place(at: CGPoint(x: bounds.minX + left, y: bounds.minY + top),
                      anchor: .topLeading, proposal: panelSize)
    }
}
#endif

struct TitleDetailCircle: View {
    static let actionDiameter: CGFloat = 46
    let symbol: String
    var diameter: CGFloat = 24
    var font: Font = .body.weight(.semibold)
    var symbolColor: Color? = nil

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Image(systemName: symbol)
            .font(font)
            #if os(tvOS)
            .foregroundStyle(symbolColor ?? .black)
            .frame(width: 58, height: 58)
            .background(.white.opacity(isFocused ? 0.95 : 0.72), in: .circle)
            .overlay { Circle().strokeBorder(.white.opacity(0.3)) }
            .focusStroke(Circle(), isFocused: isFocused)
            .contentShape(Circle())
            #else
            .foregroundStyle(symbolColor ?? .white)
            #if os(iOS)
            .frame(width: diameter, height: diameter)
            #else
            .frame(width: 24, height: 24)
            #endif
            #endif
    }
}

extension EnvironmentValues {
    @Entry var titleDetailActionSelection: (() -> Void)? = nil
    @Entry var titleDetailLocalScore: Double? = nil
}

struct TitleLocalScoreLabel: View {
    let score: Double

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.2.fill").font(.caption2.weight(.semibold))
            Text(score, format: .number.precision(.fractionLength(1))).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("detail.title.localRating"))
        .accessibilityValue(Text(score, format: .number.precision(.fractionLength(1))))
    }
}

struct TitleDetailLocalRating: ViewModifier {
    let item: JellyfinItem?
    let session: ServerSession

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var loaded: (Identity, Double?)?
    @State private var revision = 0

    private struct Identity: Hashable {
        let profile: ProfileKey
        let title: JellyfinEnhancedReviewKey
        let revision: Int
    }

    private var identity: Identity? {
        guard dependencies.appearancePreferences.showCommunityRating,
              let item, let title = JellyfinEnhancedReviewKey(item),
              let serverID = session.server?.id, let userID = session.detailUserID(appState: appState) else { return nil }
        return Identity(profile: ProfileKey(serverID: serverID, userID: userID), title: title, revision: revision)
    }

    func body(content: Content) -> some View {
        let identity = identity
        let score = if let loaded, let identity, loaded.0.profile == identity.profile, loaded.0.title == identity.title {
            loaded.1
        } else {
            nil as Double?
        }
        content
            .environment(\.titleDetailLocalScore, score)
            .task(id: identity) {
                guard let identity else { return }
                let service = JellyfinEnhancedReviewsService(client: session.client, viewerID: identity.profile.userID) {
                    session.server?.id == identity.profile.serverID
                        && session.detailUserID(appState: appState) == identity.profile.userID
                }
                let score = try? await service.communityScore(for: identity.title)
                if !Task.isCancelled { loaded = (identity, score) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .jellyfinEnhancedReviewDidChange, object: session.client)) { note in
                guard let identity, note.userInfo?["title"] as? JellyfinEnhancedReviewKey == identity.title else { return }
                revision &+= 1
            }
    }
}

extension View {
    @ViewBuilder
    func titleDetailChrome(title: String? = nil, tmdbID: Int? = nil, isSeries: Bool = false) -> some View {
        #if os(iOS) || os(macOS)
        let link = tmdbID.flatMap { URL(string: "https://www.themoviedb.org/\(isSeries ? "tv" : "movie")/\($0)") }
        #endif
        #if os(iOS)
        modifier(TitleDetailMobileChrome(title: title, link: link))
        #elseif os(macOS)
        toolbar {
            if let title {
                ToolbarItem(placement: .primaryAction) {
                    if let link {
                        ShareLink(item: link) { Label("detail.title.share", systemImage: "square.and.arrow.up") }
                            .tint(.black)
                    } else {
                        ShareLink(item: title) { Label("detail.title.share", systemImage: "square.and.arrow.up") }
                            .tint(.black)
                    }
                }
            }
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct TitleDetailMobileChrome: ViewModifier {
    let title: String?
    let link: URL?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.detailCoverStack) private var coverStack

    func body(content: Content) -> some View {
        content
            .toolbar(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .hidesToolbarBackground()
            .restoresEdgeSwipeBack()
            .toolbar {
                if coverStack?.isPushed != false {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { dismiss() } label: {
                            TitleDetailCircle(symbol: "chevron.backward", diameter: 44, font: .title3.weight(.medium))
                        }
                        .detailArtworkGlass()
                        .accessibilityLabel(Text("common.back"))
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                if let title {
                    ToolbarItem(placement: .topBarTrailing) {
                        Group {
                            if let link {
                                ShareLink(item: link) { shareIcon }
                            } else {
                                ShareLink(item: title) { shareIcon }
                            }
                        }
                        .detailArtworkGlass()
                        .accessibilityLabel(Text("detail.title.share"))
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
    }

    private var shareIcon: some View {
        TitleDetailCircle(symbol: "square.and.arrow.up", diameter: 44, font: .title3.weight(.medium))
    }
}
#endif
