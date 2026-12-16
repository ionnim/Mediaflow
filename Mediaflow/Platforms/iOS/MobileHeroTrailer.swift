#if os(iOS)
import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// Mounted only while this poster is the visible carousel page.
struct MobileHeroTrailer: View {
    let item: JellyfinItem
    let poster: UIImage
    let color: Color
    let fillsPortraitBanner: Bool
    let onStart: (HeroTrailerAudio) -> Void
    let onFinish: () -> Void

    @Environment(\.dependencies) private var dependencies
    @State private var preview: Preview?
    @State private var posterHasPlayed = false
    @State private var hasVideoFrame = false
    @State private var ended = false
    @State private var reflection = TrailerReflection()
    @State private var videoAspectRatio: CGFloat?

    private struct Preview {
        var stream: HomeHeroTrailerStream
        let audio: HeroTrailerAudio
    }

    private var isShowingVideo: Bool { posterHasPlayed && hasVideoFrame && !ended }

    var body: some View {
        GeometryReader { geometry in
            if let preview {
                let size = geometry.size
                let aspect = videoAspectRatio ?? MobileHeroLayout.wideArtworkAspectRatio
                let naturalHeight = size.width / aspect
                let videoHeight = min(size.height, naturalHeight * (fillsPortraitBanner ? 2.25 : 1))
                ZStack(alignment: .top) {
                    color
                    TrailerReflectionBackdrop(poster: poster, reflection: reflection, size: size)

                    TrailerMovieSurface(
                        player: preview.audio.player,
                        url: preview.stream.url,
                        play: posterHasPlayed && !ended,
                        onReady: { hasVideoFrame = true },
                        onEnd: finishPreview,
                        onFrame: { reflection.image = $0 },
                        onAspectRatio: { videoAspectRatio = $0 }
                    )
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
            guard !SilentAutoplayAudio.requiresStillImage else { return }
            let start = ContinuousClock.now.advanced(by: HomeHeroTrailerStream.posterDelay)
            guard let prepared = await HomeHeroTrailerStream.resolve(for: item, dependencies: dependencies) else {
                return
            }

            let audio = HeroTrailerAudio()
            await SilentAutoplayAudio.prepare(audio.player)
            guard !Task.isCancelled, prepared.isCurrent(), !SilentAutoplayAudio.requiresStillImage else {
                prepared.finish?()
                return
            }
            preview = Preview(stream: prepared, audio: audio)
            try? await Task.sleep(until: start, clock: .continuous)
            guard !Task.isCancelled else { return }
            guard prepared.isCurrent(), !SilentAutoplayAudio.requiresStillImage else {
                preview?.stream.finish?()
                preview = nil
                return
            }
            posterHasPlayed = true
        }
        .onChange(of: isShowingVideo) { _, showing in
            if showing, let preview { onStart(preview.audio) }
        }
        .task(id: isShowingVideo) {
            guard isShowingVideo else { return }
            try? await Task.sleep(for: .seconds(HomeHeroTrailerStream.previewDuration))
            guard !Task.isCancelled else { return }
            finishPreview()
        }
        .onDisappear {
            preview?.audio.setMuted(true)
            preview?.stream.finish?()
            preview = nil
            posterHasPlayed = false
            hasVideoFrame = false
            ended = false
            reflection.image = nil
            videoAspectRatio = nil
        }
    }

    private func finishPreview() {
        guard !ended else { return }
        let hadVideo = isShowingVideo
        ended = true
        preview?.audio.setMuted(true)
        preview?.stream.finish?()
        preview?.stream.finish = nil
        if hadVideo { onFinish() }
    }

}

@MainActor
enum SilentAutoplayAudio {
    static var requiresStillImage: Bool {
        if #available(iOS 27.0, *) { return false }
        let session = AVAudioSession.sharedInstance()
        return session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint
    }

    /// Muting alone still lets AVPlayer activate the shared session. Wait for disconnection before
    /// attaching the item so autoplay never takes over another app's audio on iOS 27 and later.
    static func prepare(_ player: AVPlayer) async {
        player.isMuted = true
        await setDisconnected(true, for: player)
    }

    static func setDisconnected(_ disconnected: Bool, for player: AVPlayer) async {
        if #available(iOS 27.0, *), player.disconnectedFromSystemAudio != disconnected {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                player.setDisconnectedFromSystemAudio(disconnected) { continuation.resume() }
            }
        }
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

private struct TrailerMovieSurface: UIViewRepresentable {
    let player: AVPlayer
    let url: URL
    let play: Bool
    let onReady: @MainActor () -> Void
    let onEnd: @MainActor () -> Void
    let onFrame: @MainActor (CGImage) -> Void
    let onAspectRatio: @MainActor (CGFloat) -> Void

    func makeUIView(context: Context) -> TrailerMovieView {
        TrailerMovieView(player: player, url: url, onReady: onReady, onEnd: onEnd, onFrame: onFrame,
                         onAspectRatio: onAspectRatio)
    }

    func updateUIView(_ view: TrailerMovieView, context: Context) {
        view.setPlaying(play)
    }

    static func dismantleUIView(_ view: TrailerMovieView, coordinator: ()) {
        view.stop()
    }
}

private final class TrailerMovieView: HomeHeroTrailerVideoView {
    private let player: AVPlayer
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var readiness: NSKeyValueObservation?
    private var status: NSKeyValueObservation?
    private var finishObserver: (any NSObjectProtocol)?
    private var displayLink: CADisplayLink?
    private let onFrame: @MainActor (CGImage) -> Void
    private let onAspectRatio: @MainActor (CGFloat) -> Void
    private var pendingInset: CGFloat = 0
    private var matchingSamples = 0
    private var nextSampleTime = 0.0

    init(player: AVPlayer, url: URL, onReady: @escaping @MainActor () -> Void, onEnd: @escaping @MainActor () -> Void,
         onFrame: @escaping @MainActor (CGImage) -> Void, onAspectRatio: @escaping @MainActor (CGFloat) -> Void) {
        self.player = player
        self.onFrame = onFrame
        self.onAspectRatio = onAspectRatio
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .pause

        playerLayer.player = player
        readiness = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, self.readiness != nil else { return }
                self.renderFrame(at: self.player.currentTime())
                onReady()
            }
        }

        let item = HomeHeroTrailerStream.previewItem(url: url)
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
        replaceItem(with: item)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPlaying(_ shouldPlay: Bool) {
        guard (displayLink != nil) != shouldPlay else { return }
        if shouldPlay {
            let link = CADisplayLink(target: self, selector: #selector(displayFrame(_:)))
            // Only the blurred reflection needs a callback. AVPlayerLayer presents the video
            // independently at its normal cadence. iOS may round the requested range up.
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 6, maximum: 10, preferred: 10)
            link.add(to: .main, forMode: .common)
            displayLink = link
            player.play()
        } else {
            displayLink?.invalidate()
            displayLink = nil
            nextReflectionTime = 0
            player.pause()
        }
    }

    func stop() {
        if let finishObserver { NotificationCenter.default.removeObserver(finishObserver) }
        finishObserver = nil
        readiness = nil
        status = nil
        setPlaying(false)
        replaceItem(with: nil)
    }

    private var nextReflectionTime: CFTimeInterval = 0

    @objc private func displayFrame(_ link: CADisplayLink) {
        guard link.targetTimestamp >= nextReflectionTime else { return }
        nextReflectionTime = link.targetTimestamp + 0.095
        renderFrame(at: output.itemTime(forHostTime: link.targetTimestamp))
    }

    private func renderFrame(at time: CMTime) {
        guard time.seconds.isFinite, output.hasNewPixelBuffer(forItemTime: time),
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        updateFraming(from: buffer, at: time.seconds)
        let image = CIImage(cvPixelBuffer: buffer)
        let extent = image.extent
        let band = CGRect(x: extent.minX + extent.width * 0.18,
                          y: extent.minY + extent.height * (HomeHeroTrailerStream.autoplayBottomInset + 0.025),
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
        guard topLetterboxInset == 0, seconds >= nextSampleTime, seconds < 10 else { return }
        nextSampleTime = seconds + 0.15
        guard let inset = Self.measureLetterbox(in: buffer) else {
            matchingSamples = 0
            return
        }
        matchingSamples = abs(pendingInset - inset) < 0.012 ? matchingSamples + 1 : 1
        pendingInset = inset
        guard matchingSamples >= 3 else { return }
        topLetterboxInset = inset
        let aspectRatio = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
        onAspectRatio(aspectRatio)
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
