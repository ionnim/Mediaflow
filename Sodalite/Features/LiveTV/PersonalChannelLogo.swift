import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PersonalChannelLogo: View {
    let channel: LibraryChannel
    let size: CGFloat
    private let maxHeight: CGFloat
    private let showsBackdrop: Bool
    private let trimsTransparentMargin: Bool

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    init(channel: LibraryChannel, size: CGFloat, showsBackdrop: Bool = true) {
        self.channel = channel
        self.size = size
        self.maxHeight = size
        self.showsBackdrop = showsBackdrop
        self.trimsTransparentMargin = false
    }

    init(channel: LibraryChannel, gridSize: CGSize) {
        self.channel = channel
        self.size = gridSize.width
        self.maxHeight = gridSize.height
        self.showsBackdrop = false
        self.trimsTransparentMargin = true
    }

    var body: some View {
        ChannelLogoArtwork(channel: channel, url: Self.imageURL(for: channel, using: dependencies.jellyfinImageService,
                                                               serverID: appState.profileKey?.serverID), size: size,
                           maxHeight: maxHeight, showsBackdrop: showsBackdrop,
                           trimsTransparentMargin: trimsTransparentMargin)
            .clipShape(RoundedRectangle(cornerRadius: showsBackdrop ? size * 0.23 : 0, style: .continuous))
            .accessibilityHidden(true)
    }

    static func imageURL(for channel: LibraryChannel, using imageService: JellyfinImageService, serverID: String?,
                         forWatermark: Bool = false) -> URL? {
        guard channel.logoColor == nil, let id = channel.sourceChannelID, let tag = channel.sourceImageTag,
              OwnerChannelImport.bundledLogo(for: channel) == nil else { return nil }
        let scale = forWatermark ? LibraryChannelWatermark.platformScale : 1
        return imageService.imageURL(itemID: id, serverID: serverID, tag: tag, maxHeight: Int(160 * scale))
    }
}

private struct ChannelLogoArtwork: View {
    let channel: LibraryChannel
    let url: URL?
    let size: CGFloat
    var maxHeight: CGFloat? = nil
    var showsBackdrop = true
    var trimsTransparentMargin = false
    var watermarkPixelSize: Int? = nil
    @State private var artwork: CGImage?

    private var isWatermark: Bool { watermarkPixelSize != nil }
    private var trimsArtwork: Bool { trimsTransparentMargin || isWatermark }
    private var height: CGFloat { maxHeight ?? size }

    var body: some View {
        ZStack {
            if let artwork {
                if showsBackdrop && !isWatermark { Color.Theme.surface }
                fitted(Image(decorative: artwork, scale: 1))
            } else if let url {
                AsyncCachedImage(url: url, trimsTransparentMargin: trimsArtwork,
                                 sizedContent: { image, _ in fitted(image) }, placeholder: { fallback })
            } else { fallback }
        }
        .frame(width: size, height: height)
        .onChange(of: OwnerChannelImport.logoData(for: channel), initial: true) { _, data in
            artwork = data.flatMap { bytes in
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
                let decoded = if let watermarkPixelSize {
                    PersonalChannelLogo.thumbnailImage(source, maxPixelSize: watermarkPixelSize)
                } else {
                    CGImageSourceCreateImageAtIndex(source, 0, nil)
                }
                guard let image = decoded else { return nil }
                if trimsArtwork, let bounds = AlphaTrim.inkBounds(of: image) {
                    return image.cropping(to: bounds) ?? image
                }
                return image
            }
        }
    }

    private func fitted(_ image: Image) -> some View {
        image.resizable().scaledToFit()
            .frame(width: size, height: height, alignment: isWatermark ? .topTrailing : .center)
    }

    @ViewBuilder private var fallback: some View {
        if let tint = channel.mediaflowLogoColor {
            if isWatermark || !showsBackdrop {
                fitted(Image("MediaflowSymbol").renderingMode(.template))
                    .foregroundStyle(tint.color)
            } else {
                ZStack {
                    tint.backdrop
                    Image("MediaflowSymbol")
                        .renderingMode(.template)
                        .resizable().scaledToFit()
                        .foregroundStyle(tint.color)
                        .padding(size * 0.13)
                }
            }
        } else {
            symbolLogo
        }
    }

    private var symbolLogo: some View {
        ZStack {
            if showsBackdrop {
                RoundedRectangle(cornerRadius: size * 0.23, style: .continuous).fill(color.gradient)
            }
            Image(systemName: channel.symbol)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(showsBackdrop ? Color.white : color)
        }
    }

    private var color: Color {
        switch channel.symbol {
        case "heart", "heart.fill": .pink
        case "sparkles", "moon.stars.fill", "clock.arrow.circlepath": .indigo
        case "film", "film.fill", "popcorn.fill": .orange
        case "leaf.fill", "figure.2.and.child.holdinghands", "book.closed.fill": .teal
        case "play.rectangle.on.rectangle.fill", "burst.fill": .purple
        default: .blue
        }
    }
}

extension LibraryChannelLogoColor {
    var title: String {
        switch self {
        case .white: "Белый"
        case .graphite: "Графитовый"
        case .red: "Красный"
        case .orange: "Оранжевый"
        case .yellow: "Жёлтый"
        case .green: "Зелёный"
        case .cyan: "Бирюзовый"
        case .blue: "Синий"
        case .purple: "Фиолетовый"
        case .pink: "Розовый"
        }
    }

    var color: Color {
        switch self {
        case .white: .white
        case .graphite: Color(red: 32 / 255, green: 36 / 255, blue: 33 / 255)
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .cyan: .cyan
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        }
    }

    var backdrop: Color { self == .graphite ? Color(white: 0.94) : Color(white: 0.13) }
}

extension PersonalChannelLogo {
    nonisolated static let thumbnailMaxPixelSize = 160

    #if !os(tvOS)
    /// Make a small, orientation-correct copy while the selected security-scoped URL is valid.
    /// ImageIO downsamples the original and the destination carries no source metadata.
    nonisolated static func importImage(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try thumbnail(source)
    }
    #endif

    nonisolated fileprivate static func thumbnailImage(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated static func thumbnail(_ source: CGImageSource) throws -> Data {
        guard let image = thumbnailImage(source, maxPixelSize: thumbnailMaxPixelSize)
        else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }
}

/// A session's mark is drawn over the visible picture, independent of the transport controls.
struct LibraryChannelWatermark: View {
    let viewModel: PlayerViewModel
    var topInset: CGFloat = 0
    var trailingInset: CGFloat = 0

    fileprivate nonisolated static var platformScale: CGFloat {
        #if os(tvOS)
        2.5
        #else
        1
        #endif
    }

    var body: some View {
        if let playback = viewModel.libraryPlayback, viewModel.hasStartedPlaying,
           viewModel.errorMessage == nil, viewModel.externalPlaybackDestination == nil {
            let isNickelodeon = OwnerChannelImport.usesEpisodeGuide(for: playback.channel.sourceNumber)
            GeometryReader { geo in
                let frame = Self.logoFrame(videoSize: viewModel.videoSize, in: geo.size,
                                           fillsSurface: viewModel.pictureMode == .fill,
                                           topInset: topInset, trailingInset: trailingInset,
                                           isNickelodeon: isNickelodeon)
                if !frame.isEmpty {
                    let rasterSize: CGFloat = isNickelodeon ? 256 : 128
                    ChannelLogoArtwork(channel: playback.channel, url: playback.logoURL,
                                       size: frame.width, watermarkPixelSize: Int(rasterSize * Self.platformScale))
                        .shadow(color: .black.opacity(0.55), radius: 1, y: 0.5)
                        .opacity(0.5)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(playback.channel.name)
                        .accessibilityAddTraits(.isImage)
                        .accessibilityIdentifier("player.libraryChannelLogo")
                        .position(x: frame.midX, y: frame.midY)
                }
            }
            .allowsHitTesting(false)
        }
    }

    nonisolated static func logoFrame(videoSize: CGSize, in bounds: CGSize, fillsSurface: Bool,
                                     topInset: CGFloat = 0, trailingInset: CGFloat = 0,
                                     isNickelodeon: Bool = false) -> CGRect {
        let surface = CGRect(origin: .zero, size: bounds)
        let picture = SubtitleOverlayView.videoRect(videoSize: videoSize, in: bounds, fillsSurface: fillsSurface)
            .intersection(surface)
        guard !picture.isEmpty else { return .zero }
        let top = max(picture.minY, topInset)
        let right = min(picture.maxX, surface.maxX - trailingInset)
        let margin = min(24, max(8, picture.height * 0.03)) + 8
        let preferredSize = min(92, max(24, picture.width * 0.095)) / 2.5
        let availableSize = min(right - picture.minX, picture.maxY - top) - 2 * margin
        let fittedSize = min(preferredSize * platformScale * (isNickelodeon ? 3.5 : 1), availableSize)
        #if os(tvOS)
        let size = fittedSize * 0.85
        #else
        let size = fittedSize
        #endif
        guard size > 0 else { return .zero }
        return CGRect(x: right - margin - size, y: top + margin, width: size, height: size)
    }
}
