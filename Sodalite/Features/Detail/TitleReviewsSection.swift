#if os(iOS) || os(tvOS)
import SwiftUI

struct TitleReviewsSection: View {
    @Environment(\.detailReviewsModel) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showsReviews = false

    let item: JellyfinItem
    let title: String
    let backdrop: URL?
    let poster: URL?

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        Group {
            if let model, !model.visibleReviews.isEmpty {
                previews(model.visibleReviews, serverID: model.serverID)
            }
        }
        .navigationDestination(isPresented: $showsReviews) {
            if let model {
                TitleReviewsPage(model: model, item: item, title: title, backdrop: backdrop, poster: poster)
                    .detailCoverPush()
            }
        }
    }

    private func previews(_ reviews: [JellyfinEnhancedReview], serverID: String) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Button {
                showsReviews = true
            } label: {
                HStack(spacing: 9) {
                    Text("reviews.feed.title").font(.title2.bold())
                    Image(systemName: "chevron.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(tvOS)
            .buttonStyle(SectionHeadingButtonStyle())
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("mediaflow.title-reviews.open")
            .padding(.horizontal, inset)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(reviews.prefix(8)) { review in
                        Button {
                            showsReviews = true
                        } label: {
                            TitleReviewCard(review: review, serverID: serverID, isPreview: true)
                        }
                        #if os(tvOS)
                        .buttonStyle(GhostTileButtonStyle(cornerRadius: 18))
                        #else
                        .buttonStyle(.plain)
                        #endif
                        .accessibilityIdentifier("mediaflow.title-reviews.preview")
                        .containerRelativeFrame(.horizontal) { width, _ in
                            #if os(tvOS)
                            min(630, max(1, width - (reviews.count > 1 ? 36 : 0)))
                            #else
                            min(440, max(1, width - (reviews.count > 1 ? 34 : 0)))
                            #endif
                        }
                    }
                }
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .scrollIndicators(.hidden)
            .focusSectionCompat()
        }
    }
}

private struct TitleReviewsPage: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pageBackground) private var pageBackground

    let model: DetailReviewsModel
    let item: JellyfinItem
    let title: String
    let backdrop: URL?
    let poster: URL?

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        #if os(tvOS)
        MobileBrowsePage(title: Text("reviews.feed.title")) {
            hero
            reviewList
        }
        .accessibilityIdentifier("mediaflow.title-reviews.page")
        #else
        ScrollView {
            hero
            reviewList
        }
        .background { pageBackground.ignoresSafeArea() }
        .navigationTitle("reviews.feed.title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .tint(.primary)
        .refreshable { await model.refresh() }
        #endif
    }

    private var reviewList: some View {
        #if os(tvOS)
        let contentWidth: CGFloat = 1100
        #else
        let contentWidth: CGFloat = 680
        #endif
        return LazyVStack(alignment: .leading, spacing: 12) {
            if let error = model.refreshError {
                Text(error).font(.callout).foregroundStyle(.secondary)
            }
            if model.visibleReviews.isEmpty {
                Text("reviews.feed.empty").foregroundStyle(.secondary)
            }
            ForEach(model.visibleReviews) { review in
                TitleReviewCard(review: review, serverID: model.serverID)
            }
        }
        .frame(maxWidth: contentWidth, alignment: .leading)
        .padding(.horizontal, inset)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .focusSectionCompat()
    }

    private var hero: some View {
        ContentLogoTitle(itemID: item.id, logo: .from(imageTags: item.imageTags, hasFullDetail: true),
                         maximumLogoHeight: 96) {
            Text(verbatim: title)
                .font(.largeTitle.bold())
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: 640, alignment: .leading)
        .padding(.horizontal, inset)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, minHeight: sizeClass == .compact ? 242 : 330, alignment: .bottomLeading)
        .background {
            GeometryReader { geometry in
                AsyncCachedImage(url: backdrop ?? poster, fallbackURL: backdrop == nil ? nil : poster) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.Theme.surface
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .overlay {
                    LinearGradient(colors: [.black.opacity(0.08), .clear, .black.opacity(0.9)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private struct TitleReviewCard: View {
    let review: JellyfinEnhancedReview
    let serverID: String
    var isPreview = false
    #if os(tvOS)
    @FocusState private var isFocused: Bool
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReviewAuthorHeader(userID: review.userId, name: review.userName, date: review.date,
                               score: review.score, serverID: serverID, isPreview: isPreview)
            let content = review.content ?? ""
            if isPreview {
                Text(verbatim: content.isEmpty ? " " : content)
                    .font(.callout)
                    .lineLimit(4, reservesSpace: true)
                    .truncationMode(.tail)
                    .accessibilityHidden(content.isEmpty)
            } else if !content.isEmpty {
                Text(verbatim: content).font(.callout)
                    #if os(iOS)
                    .textSelection(.enabled)
                    #endif
            }
        }
        .reviewCardSurface()
        #if os(tvOS)
        .focusStroke(cornerRadius: 18, isFocused: isFocused)
        .focusResponse(.row, isFocused: isFocused)
        .focusableSurface(!isPreview)
        .focused($isFocused)
        #endif
    }
}

struct ReviewAuthorHeader: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dynamicTypeSize) private var typeSize

    let userID: String
    let name: String
    let date: Date?
    let score: Double?
    let serverID: String
    var hasProfileImage: Bool? = nil
    var isPreview = false

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                ProfileAvatar(name: name, url: avatarURL, diameter: 40, font: .subheadline.weight(.semibold),
                              fill: AnyShapeStyle(Color.Theme.titleDetailCardFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.subheadline.weight(.semibold))
                        .lineLimit(isPreview ? 1 : nil)
                    if let date {
                        Text(date, format: .dateTime.day().month(.wide).year())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(isPreview ? 1 : nil)
                    } else if isPreview {
                        Text(verbatim: " ").font(.caption).hidden().accessibilityHidden(true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let score, (1...10).contains(score) {
                stars(score)
            } else if isPreview {
                stars(0).hidden().accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var avatarURL: URL? {
        guard hasProfileImage != false else { return nil }
        return dependencies.jellyfinImageService.userProfileImageURL(
            userID: userID, tag: nil, serverID: serverID, allowMissingTag: true
        )
    }

    private func stars(_ score: Double) -> some View {
        HStack(spacing: 1) {
            ForEach(JellyfinEnhancedReviewDraft.scores, id: \.self) { position in
                let points = score - Double(position - 1)
                let symbol = points >= 1 ? "star.fill" : points >= 0.5 ? "star.leadinghalf.filled" : "star"
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 11, height: 11)
                    .foregroundStyle(points >= 0.5 ? Color.yellow : Color.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(Color.Theme.scrim, in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(RatingPickerSheet.label(score)))
    }
}

extension View {
    func reviewCardSurface() -> some View {
        padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(.primary.opacity(0.06))
                    .allowsHitTesting(false)
            }
    }
}
#endif
