#if os(tvOS)
import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import TVServices
import UniformTypeIdentifiers

/// Compose one full-size image at a time in the host, off the UI thread. The extension
/// only passes URLs to TVServices and never decodes a full-screen bitmap or opens a stream.
nonisolated enum TopShelfPrerender {
    private static let gate = Gate()
    private static let log = ShelfLog(category: "Releases")

    static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output,
                                                                 UTType.jpeg.identifier as CFString,
                                                                 1,
                                                                 nil)
        else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func run() async {
        guard await gate.enter() else { return }
        repeat {
            await pass()
        } while await gate.leave()
    }

    private static func pass() async {
        guard TopShelfEnabled.read(), let sessions = ShelfSessions.read(),
              let feed = await TopShelfFeed.load(sessions: sessions), TopShelfFeed.current(sessions) else { return }

        feed.prune(trailers: TopShelfEnabled.trailers)
        var postersChanged = false
        for movie in feed.movies {
            guard let target = feed.artwork(movie), !FileManager.default.fileExists(atPath: target.path),
                  let art = movie.releaseImage else { continue }
            guard TopShelfFeed.current(sessions) else { return }
            let api = TopShelfAPI(session: sessions.session(for: movie))
            async let background = try? api.image(at: api.imageURL(movie: movie, kind: art.kind, tag: art.tag))
            var logo: Data?
            if let tag = movie.imageTags?.logo, !tag.isEmpty {
                logo = try? await api.image(at: api.imageURL(movie: movie, kind: "Logo", tag: tag))
            }
            guard let data = await background, TopShelfFeed.current(sessions),
                  let jpeg = artwork(background: data, logo: logo, title: movie.name),
                  TopShelfFeed.current(sessions) else { continue }
            do {
                try jpeg.write(to: target, options: .atomic)
                postersChanged = true
            } catch {
                log.notice("Unable to cache movie artwork")
            }
        }
        guard TopShelfFeed.current(sessions), TopShelfEnabled.trailers else { return }
        // Never hold the shelf waiting for the last trailer.
        if postersChanged { TVTopShelfContentProvider.topShelfContentDidChange() }
        var prepared = 0
        for movie in feed.movies where movie.localTrailerCount != 0 {
            guard let url = feed.preview(movie), !FileManager.default.fileExists(atPath: url.path),
                  await gate.shouldTry(url) else { continue }
            guard TopShelfFeed.current(sessions), TopShelfEnabled.trailers else { return }
            let api = TopShelfAPI(session: sessions.session(for: movie))
            let trailers: [TopShelfAPI.Trailer]
            do {
                trailers = try await api.trailers(for: movie)
            } catch {
                let status = (error as? TopShelfHTTPError)?.status ?? (error as NSError).code
                log.notice("Preview request failed code=\(status)")
                continue
            }
            for trailer in trailers.prefix(3) {
                guard TopShelfFeed.current(sessions), TopShelfEnabled.trailers else { return }
                if await prepare(trailer, api: api, target: url, sessions: sessions) {
                    await gate.succeeded(url)
                    prepared += 1
                    if prepared == 1 { TVTopShelfContentProvider.topShelfContentDidChange() }
                    break
                }
            }
        }
        if postersChanged || prepared > 0 {
            log.info("Release carousel movies=\(feed.movies.count) new previews=\(prepared)")
        }
    }

    static func artwork(background: Data, logo: Data?, title: String = "") -> Data? {
        autoreleasepool { () -> Data? in
            guard let image = decode(background, maxPixelSize: 1920),
                  let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let width = CGFloat(image.width), height = CGFloat(image.height)
            let scale = max(1920 / width, 1080 / height)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: (1920 - width * scale) / 2, y: (1080 - height * scale) / 2,
                                           width: width * scale, height: height * scale))
            if width < height {
                // A vertical-only release keeps its artwork whole against a subdued fill.
                context.setFillColor(gray: 0, alpha: 0.75)
                context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
                context.draw(image, in: CGRect(x: 1380 - 480 * width / height, y: 60,
                                               width: 960 * width / height, height: 960))
            }
            if let logo, let mark = decode(logo, maxPixelSize: 900) {
                let w = CGFloat(mark.width), h = CGFloat(mark.height)
                let factor = min(550 / w, 185 / h)
                let rect = CGRect(x: 90, y: 998 - h * factor, width: w * factor, height: h * factor)
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                             colors: [CGColor(gray: 0, alpha: 0.56),
                                                      CGColor(gray: 0, alpha: 0)] as CFArray,
                                             locations: [0, 1]) {
                    let center = CGPoint(x: rect.midX, y: rect.midY)
                    context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                               endCenter: center, endRadius: 650, options: [])
                }
                context.setShadow(offset: .zero, blur: 14, color: CGColor(gray: 0, alpha: 0.7))
                context.draw(mark, in: rect)
            } else if !title.isEmpty {
                // The Actions layout doesn't show item.title while the icon has focus.
                let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 72, nil)
                    ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
                let text = NSAttributedString(string: title, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
                ])
                let line = CTLineCreateWithAttributedString(text)
                let size = CTLineGetTypographicBounds(line, nil, nil, nil)
                let scale = min(1, 960 / max(1, size))
                context.setShadow(offset: .zero, blur: 18, color: CGColor(gray: 0, alpha: 0.95))
                context.translateBy(x: 90, y: 998 - 60 * scale)
                context.scaleBy(x: scale, y: scale)
                context.textPosition = .zero
                CTLineDraw(line, context)
            }
            guard let result = context.makeImage() else { return nil }
            return encodeJPEG(result)
        }
    }

    /// Only a local preview is handed to TVServices. Never report playback or progress.
    private static func prepare(_ trailer: TopShelfAPI.Trailer, api: TopShelfAPI, target: URL,
                                sessions: ShelfSessions) async -> Bool {
        let ext = trailer.fileType
        let temp = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: temp) }
        let original = ["mp4", "mov", "m4v"].contains(ext)
        let request = api.previewRequest(trailer, original: original)
        // Keep downloads ephemeral and bounded. Jellyfin credentials stay in headers.
        let input = URL.cachesDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(original ? ext : "mp4")
        defer { try? FileManager.default.removeItem(at: input) }
        do {
            let (local, response) = try await transfer.download(for: request, delegate: Limit())
            defer { try? FileManager.default.removeItem(at: local) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw TopShelfHTTPError(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            guard TopShelfFeed.current(sessions), TopShelfEnabled.trailers else { return false }
            try FileManager.default.moveItem(at: local, to: input)
            let size = try input.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= Limit.bytes else { return false }
            try await exportPreview(from: input, to: temp)
            guard TopShelfFeed.current(sessions), TopShelfEnabled.trailers else { return false }
            try FileManager.default.moveItem(at: temp, to: target)
            return true
        } catch {
            let code = (error as? TopShelfHTTPError)?.status ?? (error as NSError).code
            log.notice("Preview unavailable code=\(code)")
            return false
        }
    }

    private static let transfer: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 55
        return URLSession(configuration: config)
    }()

    nonisolated private final class Limit: NSObject, URLSessionDownloadDelegate {
        static let bytes = 96 * 1024 * 1024

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if max(totalBytesWritten, totalBytesExpectedToWrite) > Self.bytes { downloadTask.cancel() }
        }
    }

    static func exportPreview(from source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        guard try await asset.load(.isPlayable), duration.seconds.isFinite,
              duration.seconds > 0, duration.seconds <= 600,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)
        else { throw URLError(.cannotDecodeContentData) }
        // Passthrough cannot enforce fileLengthLimit on Apple TV (-11838). Bound
        // the input and time range so we can copy the original video without encoding.
        export.timeRange = CMTimeRange(start: .zero, duration: min(duration, CMTime(seconds: 35, preferredTimescale: 600)))
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: destination, as: .mp4)
    }

    private actor Gate {
        private var attempted: [URL: Date] = [:]

        func succeeded(_ url: URL) { attempted[url] = nil }

        func shouldTry(_ url: URL, now: Date = .now) -> Bool {
            attempted = attempted.filter { now.timeIntervalSince($0.value) < TopShelfFeed.refreshInterval }
            guard attempted[url] == nil else { return false }
            attempted[url] = now
            return true
        }

        private var running = false
        private var again = false

        func enter() -> Bool {
            if running {
                again = true
                return false
            }
            running = true
            return true
        }

        /// True asks the caller for one more pass: something changed while this one was running, so
        /// its own result may already be stale.
        func leave() -> Bool {
            let repeated = again
            again = false
            running = repeated
            return repeated
        }
    }
}
#endif
