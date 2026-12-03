#if os(iOS)
import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// Mounted only while this poster is the visible carousel page.
struct MobileHeroTrailer: View {
    static let previewDuration: TimeInterval = 35
    private static let posterDelay: Duration = .milliseconds(1500)

    let item: JellyfinItem
    let poster: UIImage
    let color: Color
    let fillsPortraitBanner: Bool
    let onStart: () -> Void
    let onFinish: () -> Void

    @Environment(\.dependencies) private var dependencies
    @State private var stream: Stream?
    @State private var posterHasPlayed = false
    @State private var hasVideoFrame = false
    @State private var ended = false
    @State private var reflection = TrailerReflection()
    @State private var framing: TrailerFraming?

    private struct Stream {
        let url: URL
        var finish: (() -> Void)?
    }

    private var isShowingVideo: Bool { posterHasPlayed && hasVideoFrame && !ended }

    var body: some View {
        GeometryReader { geometry in
            if let stream {
                let size = geometry.size
                let videoHeight = min(size.height, size.width * 9 / 16 * (fillsPortraitBanner ? 2 : 1))
                let videoSize = CGSize(width: size.width, height: videoHeight)
                let zoom = framing?.scale(toFill: videoSize) ?? TrailerFraming.baseScale
                ZStack(alignment: .top) {
                    color
                    TrailerReflectionBackdrop(poster: poster, reflection: reflection, size: size)

                    TrailerMovieSurface(
                        url: stream.url,
                        play: posterHasPlayed && !ended,
                        onReady: { hasVideoFrame = true },
                        onEnd: finishPreview,
                        onFrame: { reflection.image = $0 },
                        onFraming: { framing = $0 }
                    )
                    .frame(width: size.width, height: videoHeight)
                    .scaleEffect(zoom)
                    .animation(.easeInOut(duration: 0.28), value: zoom)
                    .frame(width: size.width, height: videoHeight)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.22), location: 0.03),
                            .init(color: .white.opacity(0.84), location: 0.09),
                            .init(color: .white, location: 0.14),
                            .init(color: .white, location: 0.58),
                            .init(color: .white.opacity(0.85), location: 0.69),
                            .init(color: .white.opacity(0.46), location: 0.81),
                            .init(color: .white.opacity(0.08), location: 0.94),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .opacity(isShowingVideo ? 1 : 0)
                .animation(.easeInOut(duration: 0.55), value: isShowingVideo)
            }
        }
        .task {
            let start = ContinuousClock.now.advanced(by: Self.posterDelay)
            guard let prepared = await resolveStream(), !Task.isCancelled else { return }
            stream = prepared
            try? await Task.sleep(until: start, clock: .continuous)
            guard !Task.isCancelled else { return }
            posterHasPlayed = true
        }
        .onChange(of: isShowingVideo) { _, showing in
            if showing { onStart() }
        }
        .task(id: isShowingVideo) {
            guard isShowingVideo else { return }
            try? await Task.sleep(for: .seconds(Self.previewDuration))
            guard !Task.isCancelled else { return }
            finishPreview()
        }
        .onDisappear {
            stream?.finish?()
            stream = nil
            posterHasPlayed = false
            hasVideoFrame = false
            ended = false
            reflection.image = nil
            framing = nil
        }
    }

    private func finishPreview() {
        guard !ended else { return }
        let hadVideo = isShowingVideo
        ended = true
        stream?.finish?()
        stream?.finish = nil
        if hadVideo { onFinish() }
    }

    private func resolveStream() async -> Stream? {
        let registry = dependencies.sessionRegistry
        guard let session = registry.resolve(serverID: item.serverID), !session.userID.isEmpty else { return nil }
        let userID = session.userID
        guard let trailers = try? await session.itemService.getLocalTrailers(userID: userID, itemID: item.id),
              !Task.isCancelled, session.userID == userID,
              let trailer = trailers.first(where: { !$0.isVirtual }) else { return nil }

        let service = session.playbackService
        let reporter = dependencies.sessionBoundReportService(for: service)
        guard let response = try? await service.getPlaybackInfo(
            itemID: trailer.id, userID: userID, profile: Self.playbackProfile
        ), !Task.isCancelled, session.userID == userID,
           registry.resolve(serverID: item.serverID) === session,
           session.client.verifiedBaseURL != nil,
           let source = PlaybackStreamSelection.defaultSource(in: response) else { return nil }
        if source.supportsDirectPlay == true,
           let url = service.buildStreamURL(itemID: trailer.id, mediaSourceID: source.id,
                                          container: source.container, isStatic: true) {
            return Stream(url: url)
        }
        guard let path = source.transcodingUrl, let url = service.buildTranscodeURL(relativePath: path),
              url.pathExtension.lowercased() == "m3u8" else { return nil }
        return Stream(url: url) {
            guard let id = response.playSessionId else { return }
            Task { try? await reporter.stopActiveEncodings(playSessionID: id) }
        }
    }

    /// Native preview capabilities. The full player continues to negotiate with its engine profile.
    private static var playbackProfile: [String: Any] {
        [
            "MaxStreamingBitrate": 6_000_000,
            "MaxStaticBitrate": 6_000_000,
            "DirectPlayProfiles": [
                ["Type": "Video", "Container": "mp4,m4v,mov", "VideoCodec": "h264,hevc",
                 "AudioCodec": "aac,alac,ac3,eac3,mp3"]
            ],
            "TranscodingProfiles": [
                ["Type": "Video", "Container": "ts", "Protocol": "hls", "Context": "Streaming",
                 "VideoCodec": "h264", "AudioCodec": "aac", "MaxAudioChannels": "2"]
            ]
        ]
    }
}

@Observable
private final class TrailerReflection {
    var image: CGImage?
}

private struct TrailerReflectionBackdrop: View {
    let poster: UIImage
    let reflection: TrailerReflection
    let size: CGSize

    var body: some View {
        ZStack {
            Image(uiImage: poster)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
                .scaleEffect(1.18)
                .blur(radius: 36, opaque: true)

            if let image = reflection.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .transition(.opacity)
            }
        }
        .opacity(0.9)
        .animation(.easeInOut(duration: 0.32), value: reflection.image != nil)
    }
}

private struct TrailerFraming {
    static let baseScale: CGFloat = 1.05

    let aspectRatio: CGFloat
    let letterboxInset: CGFloat

    func scale(toFill size: CGSize) -> CGFloat {
        guard letterboxInset > 0, size.height > 0 else { return Self.baseScale }
        let videoHeight = max(size.height, size.width / aspectRatio)
        let pictureHeight = videoHeight * (1 - 2 * letterboxInset)
        return max(Self.baseScale, 1.012 * size.height / pictureHeight)
    }
}

private struct TrailerMovieSurface: UIViewRepresentable {
    let url: URL
    let play: Bool
    let onReady: @MainActor () -> Void
    let onEnd: @MainActor () -> Void
    let onFrame: @MainActor (CGImage) -> Void
    let onFraming: @MainActor (TrailerFraming) -> Void

    func makeUIView(context: Context) -> TrailerMovieView {
        TrailerMovieView(url: url, onReady: onReady, onEnd: onEnd, onFrame: onFrame, onFraming: onFraming)
    }

    func updateUIView(_ view: TrailerMovieView, context: Context) {
        view.setPlaying(play)
    }

    static func dismantleUIView(_ view: TrailerMovieView, coordinator: ()) {
        view.stop()
    }
}

private final class TrailerMovieView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    private let player = AVPlayer()
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var readiness: NSKeyValueObservation?
    private var status: NSKeyValueObservation?
    private var finishObserver: (any NSObjectProtocol)?
    private var displayLink: CADisplayLink?
    private let onFrame: @MainActor (CGImage) -> Void
    private let onFraming: @MainActor (TrailerFraming) -> Void
    private var letterboxInset: CGFloat = 0
    private var pendingInset: CGFloat = 0
    private var matchingSamples = 0
    private var nextSampleTime = 0.0

    init(url: URL, onReady: @escaping @MainActor () -> Void, onEnd: @escaping @MainActor () -> Void,
         onFrame: @escaping @MainActor (CGImage) -> Void, onFraming: @escaping @MainActor (TrailerFraming) -> Void) {
        self.onFrame = onFrame
        self.onFraming = onFraming
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .pause

        let layer = self.layer as! AVPlayerLayer
        layer.player = player
        layer.videoGravity = .resizeAspectFill
        readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, self.readiness != nil else { return }
                self.renderFrame(at: self.player.currentTime())
                onReady()
            }
        }

        let item = AVPlayerItem(url: url)
        item.add(output)
        status = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard self?.status != nil else { return }
                onEnd()
            }
        }
        finishObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { _ in
            Task { @MainActor in onEnd() }
        }
        player.replaceCurrentItem(with: item)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPlaying(_ shouldPlay: Bool) {
        guard (displayLink != nil) != shouldPlay else { return }
        if shouldPlay {
            let link = CADisplayLink(target: self, selector: #selector(displayFrame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            displayLink = link
            player.play()
        } else {
            displayLink?.invalidate()
            displayLink = nil
            player.pause()
        }
    }

    func stop() {
        if let finishObserver { NotificationCenter.default.removeObserver(finishObserver) }
        finishObserver = nil
        readiness = nil
        status = nil
        setPlaying(false)
        player.replaceCurrentItem(with: nil)
    }

    @objc private func displayFrame(_ link: CADisplayLink) {
        renderFrame(at: output.itemTime(forHostTime: link.targetTimestamp))
    }

    private func renderFrame(at time: CMTime) {
        guard time.seconds.isFinite, output.hasNewPixelBuffer(forItemTime: time),
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        updateFraming(from: buffer, at: time.seconds)
        let image = CIImage(cvPixelBuffer: buffer)
        let extent = image.extent
        let band = CGRect(x: extent.minX + extent.width * 0.18,
                          y: extent.minY + extent.height * max(0.17, letterboxInset + 0.025),
                          width: extent.width * 0.64, height: extent.height * 0.38)
        // Filter the thumbnail before compositing so the GPU does not have to blur the full hero.
        let reflectionSize = CGRect(x: 0, y: 0, width: 48, height: 28)
        let blurred = image.cropped(to: band)
            .transformed(by: .init(translationX: -band.minX, y: -band.minY))
            .transformed(by: .init(scaleX: reflectionSize.width / band.width,
                                   y: reflectionSize.height / band.height))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 4)
        if let frame = imageContext.createCGImage(blurred, from: reflectionSize) { onFrame(frame) }
    }

    private func updateFraming(from buffer: CVPixelBuffer, at seconds: TimeInterval) {
        guard letterboxInset == 0, seconds >= nextSampleTime, seconds < 10 else { return }
        nextSampleTime = seconds + 0.15
        guard let inset = Self.measureLetterbox(in: buffer) else {
            matchingSamples = 0
            return
        }
        matchingSamples = abs(pendingInset - inset) < 0.012 ? matchingSamples + 1 : 1
        pendingInset = inset
        guard matchingSamples >= 3 else { return }
        letterboxInset = inset
        let aspectRatio = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
        onFraming(TrailerFraming(aspectRatio: aspectRatio, letterboxInset: inset))
    }

    /// Crop only after several adjacent samples agree on the paired black bands.
    private static func measureLetterbox(in buffer: CVPixelBuffer) -> CGFloat? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let columns = stride(from: width / 5, to: width * 4 / 5, by: max(1, width / 32))

        func isBlack(row: Int) -> Bool {
            columns.allSatisfy { column in
                let pixel = bytes + row * rowBytes + column * 4
                return max(pixel[0], pixel[1], pixel[2]) <= 18
            }
        }

        guard [height / 3, height / 2, height * 2 / 3].contains(where: { !isBlack(row: $0) }) else { return nil }
        let limit = height / 4
        let top = (0..<limit).prefix(while: { isBlack(row: $0) }).count
        let bottom = (0..<limit).prefix(while: { isBlack(row: height - 1 - $0) }).count
        guard min(top, bottom) >= max(3, height / 32), max(top, bottom) < limit,
              abs(top - bottom) <= max(2, height / 50) else { return nil }
        return CGFloat(max(top, bottom)) / CGFloat(height)
    }
}
#endif
