import SwiftUI

struct SeerrEpisodeCard: View {
    let episode: SeerrEpisode
    let fallbackArtwork: URL?
    let isFocused: Bool
    var seriesRating: String? = nil

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    static func size(compact: Bool, cardScale: CGFloat) -> CGSize {
        #if os(tvOS)
        return TVEpisodeLayout.size(scale: cardScale)
        #else
        let base = LayoutMetrics.metrics(compact: compact, isTV: false).landscapeSize
        return CGSize(width: base.width * cardScale, height: base.height * cardScale)
        #endif
    }

    private var cardSize: CGSize {
        Self.size(compact: sizeClass == .compact, cardScale: dependencies.appearancePreferences.cardScale)
    }

    var body: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: TVEpisodeLayout.textGap) {
            TVEpisodeStill(size: cardSize, imageURL: dependencies.seerrImageURLs.episodeStill(path: episode.stillPath),
                           fallbackURL: fallbackArtwork, duration: episode.durationText, isFocused: isFocused)
            TVEpisodeCaption(width: cardSize.width, number: episode.episodeNumber, title: episode.name,
                             synopsis: episode.overview ?? "", premiere: TechFacts.premiereText(episode.airDate),
                             rating: seriesRating, stillFocused: isFocused)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        #else
        VStack(alignment: .leading, spacing: 0) {
            artwork
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: episodeLabel(episode.episodeNumber))
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                if let name = episode.name {
                    Text(verbatim: name).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                if let airDate = TechFacts.premiereText(episode.airDate) {
                    Text(verbatim: airDate).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: episode.overview ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                HStack {
                    if let minutes = episode.runtime, minutes > 0 {
                        Text((TimeInterval(minutes) * 60).durationDisplay)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "ellipsis").font(.caption.weight(.semibold))
                }
                .padding(.top, 3)
            }
            .padding(11)
        }
        .frame(width: cardSize.width)
        .background(Color(white: 0.14), in: .rect(cornerRadius: 13))
        .clipShape(.rect(cornerRadius: 13))
        .overlay(MediaFocusRing(cornerRadius: 13, isFocused: isFocused))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        #endif
    }

    private var artwork: some View {
        let url = dependencies.seerrImageURLs.episodeStill(path: episode.stillPath)
        return Color(white: 0.19)
            .frame(width: cardSize.width, height: cardSize.height)
            .overlay {
                AsyncCachedImage(url: url, fallbackURL: fallbackArtwork) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "tv").font(.title2).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, Color(white: 0.14)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 32)
            }
            .accessibilityHidden(true)
    }
}
