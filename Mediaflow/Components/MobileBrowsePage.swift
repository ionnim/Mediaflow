import SwiftUI

enum MobileBrowse {
    static let posterPreviewLimit = 15
    static let widePreviewLimit = 10
    static let rankedPreviewLimit = 10
    static let genrePreviewLimit = 8
}

#if os(iOS) || os(tvOS)
struct MobileLoadingArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.shellPageIsShown) private var isShown

    var body: some View {
        let artwork = Rectangle().fill(Color.primary.opacity(0.13))
        Group {
            if !reduceMotion && isShown && scenePhase == .active {
                artwork.phaseAnimator([false, true]) { tile, highlight in
                    tile.opacity(highlight ? 1 : 0.62)
                } animation: { _ in
                    .easeInOut(duration: 0.92)
                }
            } else {
                artwork.opacity(0.62)
            }
        }
        .accessibilityHidden(true)
    }
}

struct MobileLoadingGrid: View {
    var style: MediaCardStyle = .poster
    var columns: [GridItem]? = nil
    var spacing: CGFloat = 12
    var rowSpacing: CGFloat? = nil
    var rows = 3
    var reservesCaptionSpace = false

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let compact = sizeClass == .compact
        let columnCount = style == .landscape ? (compact ? 2 : 3) : (compact ? 3 : 5)
        let columns = columns ?? Array(repeating: GridItem(.flexible(), spacing: spacing), count: columnCount)
        let size = LayoutMetrics.current(sizeClass).size(for: style)
        LazyVGrid(columns: columns, spacing: rowSpacing ?? spacing) {
            ForEach(0..<(columns.count * rows), id: \.self) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    MobileLoadingArtwork()
                        .aspectRatio(size.width / size.height, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: style)))
                    if reservesCaptionSpace {
                        Text(verbatim: " ").font(.caption.weight(.medium)).hidden()
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("catalog.request.loadingTitle"))
        .transition(.asymmetric(insertion: .identity, removal: .opacity))
    }
}

struct MobileLoadingRows: View {
    var rows = 6

    var body: some View {
        VStack(spacing: 18) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: 12) {
                    MobileLoadingArtwork()
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 7) {
                        MobileLoadingArtwork().frame(width: 108, height: 10).clipShape(Capsule())
                        MobileLoadingArtwork().frame(width: 160, height: 8).clipShape(Capsule())
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("catalog.request.loadingTitle"))
        .transition(.asymmetric(insertion: .identity, removal: .opacity))
    }
}

private struct MobileLoadingTransition: ViewModifier {
    let isLoading: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        ZStack(alignment: .top) { content }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: isLoading)
    }
}

extension View {
    func mobileLoadingTransition(_ isLoading: Bool) -> some View {
        modifier(MobileLoadingTransition(isLoading: isLoading))
    }
}

struct MobileBrowsePage<Content: View>: View {
    let title: Text
    var search: Binding<String>? = nil
    var action: MobileBrowseAction? = nil
    var searchFocus: FocusState<Bool>.Binding? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.dismiss) private var dismiss
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    #endif

    var body: some View {
        let inset = LayoutMetrics.current(sizeClass).rowInset
        GeometryReader { geometry in
            let scroll = ScrollView {
                VStack(alignment: .leading, spacing: pageSpacing) {
                    MobileBrowseHeader(title: title, action: action)
                        .padding(.horizontal, inset)

                    if let search {
                        MobileBrowseSearchField(text: search, prompt: "tab.search", focus: searchFocus)
                            .padding(.horizontal, inset)
                            .task { searchFocus?.wrappedValue = true }
                    }

                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, topInset(safeArea: geometry.safeAreaInsets.top))
                .padding(.bottom, 24)
            }
            #if os(iOS)
            scroll
            .ignoresSafeArea(.container, edges: .top)
            .scrollEdgeEffectHidden(true, for: .top)
            .scrollDismissesKeyboard(.interactively)
            #else
            scroll
            #endif
        }
        .background { pageBackground.ignoresSafeArea() }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .restoresEdgeSwipeBack()
        #else
        .hidesNavigationBarChrome()
        #endif
        .accessibilityAction(.escape) { dismiss() }
    }

    private var pageSpacing: CGFloat {
        #if os(tvOS)
        26
        #else
        16
        #endif
    }

    private func topInset(safeArea: CGFloat) -> CGFloat {
        #if os(tvOS)
        20
        #else
        // The floating iPad tabs can cover a long heading. Keep the extra
        // space inside the scroll content so it leaves with the heading.
        let floatingTabs: CGFloat = tabBarPlacement == .topBar ? 44 : 0
        return safeArea + floatingTabs + 8
        #endif
    }
}

struct MobileBrowseHeader: View {
    let title: Text
    var action: MobileBrowseAction? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 12) {
            button("chevron.backward", label: "common.back") { dismiss() }
            title.font(titleFont).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            switch action {
            case .button(let title, let symbol, let perform):
                button(symbol, label: title, perform: perform)
            case .control(let view):
                view
            case nil:
                EmptyView()
            }
        }
        .focusSectionCompat()
    }

    private var titleFont: Font {
        #if os(tvOS)
        .largeTitle.bold()
        #else
        .title2.bold()
        #endif
    }

    @ViewBuilder
    private func button(_ symbol: String, label: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        #if os(tvOS)
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.headline)
                .tvIconButtonFace(diameter: 62)
        }
        .tvIconButtonStyle()
        .accessibilityLabel(Text(label))
        #else
        Button(action: perform) {
            Image(systemName: symbol).font(.headline)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        #endif
    }
}

enum MobileBrowseAction {
    case button(title: LocalizedStringKey, symbol: String, perform: () -> Void)
    case control(AnyView)

    init(title: LocalizedStringKey, symbol: String, perform: @escaping () -> Void) {
        self = .button(title: title, symbol: symbol, perform: perform)
    }
}

struct MobileBrowseSearchField: View {
    @Binding var text: String
    let prompt: LocalizedStringKey
    var focus: FocusState<Bool>.Binding? = nil

    @FocusState private var isFocused: Bool

    var body: some View {
        let editing = focus ?? $isFocused
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .focused(editing)
                #if os(iOS)
                .submitLabel(.search)
                #endif
                .onSubmit { editing.wrappedValue = false }
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        #if os(tvOS)
                        .tvIconButtonFace(diameter: 46, color: .secondary, glass: .identity)
                        #else
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 36)
                        #endif
                }
                #if os(tvOS)
                .tvIconButtonStyle()
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityLabel(Text("search.clear"))
            }
        }
        .padding(.horizontal, 16)
        #if os(tvOS)
        .frame(minHeight: 68)
        #else
        .frame(minHeight: 46)
        #endif
        .glassEffect(.regular, in: .capsule)
    }
}

struct MobileJellyfinShelfPage: View {
    let title: Text
    let items: [JellyfinItem]
    var style: MediaCardStyle = .poster
    let imageURL: (JellyfinItem) -> URL?
    var fallbackURL: ((JellyfinItem) -> URL?)? = nil
    var showsSeriesArtwork = false
    @State private var selection: JellyfinItem?

    var body: some View {
        MobileHomeArtworkGrid(title: title, style: style) { size in
            ForEach(items, id: \.originKey) { item in
                FocusableCard(opensMenuOnHold: true, action: { selection = item }, exposesButtonSemantics: true) { focused in
                    MediaCard(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item), style: style,
                              isFocused: focused, showsSeriesArtwork: showsSeriesArtwork,
                              presentation: .artworkOnly, artworkSize: size)
                }
                .mediaContextMenu(for: item) { selection = $0 }
            }
        }
        .detailCover(item: $selection) { DetailRouterView(item: $0) }
    }
}

struct MobileSeerrShelfPage: View {
    let title: Text
    let items: [SeerrMedia]
    var leadingCollection: SeerrCollectionLink? = nil
    @State private var showsCollection = false
    @State private var selection: SeerrMedia?

    var body: some View {
        MobileHomeArtworkGrid(title: title, style: .poster) { size in
            if let leadingCollection {
                SeerrCollectionPoster(collection: leadingCollection.collection, artworkWidth: size.width) {
                    showsCollection = true
                }
            }
            ForEach(items, id: \.stableKey) { media in
                FocusableCard(action: { selection = media }, exposesButtonSemantics: true) { focused in
                    SeerrMediaCard(media: media, isFocused: focused, presentation: .artworkOnly, artworkWidth: size.width)
                }
            }
        }
        .detailCover(item: $selection) { CatalogDetailView(media: $0) }
        .navigationDestination(isPresented: $showsCollection) {
            if let leadingCollection { leadingCollection.destination().detailCoverPush() }
        }
    }
}
#endif


/// The compact rows used by Continue Watching and a season's complete episode list.
struct BrowseMediaListRow<Artwork: View, Options: View>: View {
    let title: String
    let metadata: String
    let open: () -> Void
    @ViewBuilder let artwork: (CGSize, Bool) -> Artwork
    @ViewBuilder let options: () -> Options

    @Environment(\.horizontalSizeClass) private var sizeClass

    private var thumbnailSize: CGSize {
        #if os(tvOS)
        let width = LayoutMetrics.tv.listPosterSize.width * 1.25
        #else
        let width: CGFloat = sizeClass == .compact ? 86 : 114
        #endif
        return CGSize(width: width, height: width * 9 / 16)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                #if os(tvOS)
                FocusableCard(opensMenuOnHold: true, action: open, exposesButtonSemantics: true) { focused in
                    label(focused: focused, spacing: 18)
                }
                .contextMenu { options() }
                #else
                Button(action: open) { label(focused: false, spacing: 12) }
                    .buttonStyle(.plain)
                #endif
                Menu {
                    options()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        #if os(tvOS)
                        .tvIconButtonFace(diameter: 56)
                        #else
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                #if os(tvOS)
                .menuStyle(.button)
                .tvIconButtonStyle()
                #elseif os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                #else
                .buttonStyle(.plain)
                #endif
                .tint(.primary)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("player.moreOptions"))
            }
            .padding(.vertical, 10)
            Divider().padding(.leading, thumbnailSize.width + 12)
        }
    }

    private func label(focused: Bool, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            artwork(thumbnailSize, focused).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.headline).lineLimit(2)
                if !metadata.isEmpty {
                    Text(verbatim: metadata).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}
