import Foundation

struct DownloadTracks: Equatable, Sendable {
    var audioIndex: Int?
    /// Nil keeps every supported sidecar, while an empty set downloads none.
    var subtitleIndices: Set<Int>?
}

/// Pure decisions of a download (upstream #81): which route, which URL, which streams, how big.
enum DownloadPlanner {
    /// Kept free on top of the estimate, so a download never fills the device to the last byte.
    static let spaceHeadroom: Int64 = 512 * 1_048_576

    struct Plan: Equatable, Sendable {
        let route: DownloadRoute
        let url: URL
        let expectedBytes: Int64?
        let sidecarStreams: [MediaStream]
        let localSource: PlaybackMediaSource
        let mediaFileExtension: String

        static func == (lhs: Plan, rhs: Plan) -> Bool {
            lhs.route == rhs.route && lhs.url == rhs.url && lhs.expectedBytes == rhs.expectedBytes
                && lhs.sidecarStreams == rhs.sidecarStreams && lhs.localSource.id == rhs.localSource.id
                && lhs.mediaFileExtension == rhs.mediaFileExtension
        }
    }

    static func plan(itemID: String, source: PlaybackMediaSource, quality: StreamingQuality,
                     runtimeTicks: Int64?, audioStreamIndex: Int?, baseURL: URL,
                     subtitleIndices: Set<Int>? = nil, processTracks: Bool = false) -> Plan {
        let streams = source.mediaStreams ?? []
        let selectedSubtitles = downloadableSubtitles(in: streams, prepared: true).filter {
            subtitleIndices?.contains($0.index) ?? true
        }

        if processTracks || quality.bites(sourceBitrate: source.bitrate),
           let relative = source.transcodingUrl,
           let url = URL(string: relative, relativeTo: baseURL)?.absoluteURL,
           !processTracks || url.pathExtension.lowercased() == "mp4" {
            let audio = audioStreamIndex ?? Self.audioStreamIndex(preferredLanguage: nil, streams: streams)
            let kept = streams.filter { $0.type == .video || ($0.type == .audio && $0.index == audio) } + selectedSubtitles
            return Plan(route: .transcode, url: strippingToken(url),
                        expectedBytes: estimatedBytes(quality: quality, sourceBitrate: source.bitrate,
                                                      sourceSize: source.size, runtimeTicks: runtimeTicks),
                        sidecarStreams: selectedSubtitles,
                        localSource: source.replacingStreams(kept),
                        mediaFileExtension: "mp4")
        }

        let sidecars = selectedSubtitles.filter { $0.isExternal == true }
        let localSource = subtitleIndices.map { included in
            source.replacingStreams(streams.filter { $0.type != .subtitle || $0.isExternal != true || included.contains($0.index) })
        } ?? source
        return Plan(route: .original, url: originalURL(itemID: itemID, baseURL: baseURL), expectedBytes: source.size,
                    sidecarStreams: sidecars, localSource: localSource,
                    mediaFileExtension: fileExtension(forContainer: source.container))
    }

    static func downloadableSubtitles(in streams: [MediaStream], prepared: Bool) -> [MediaStream] {
        streams.filter { $0.type == .subtitle && !PlayerViewModel.isBitmapSubtitle($0) && (prepared || $0.isExternal == true) }
    }

    /// A second version is an item of its own, and `Items/{id}/Download` serves only that item's own
    /// file, so a picked version is asked for by its id (upstream #200).
    static func originalURL(itemID: String, baseURL: URL) -> URL {
        baseURL.appendingPathComponent("Items").appendingPathComponent(itemID).appendingPathComponent("Download")
    }

    static func estimatedBytes(quality: StreamingQuality, sourceBitrate: Int?, sourceSize: Int64?,
                               runtimeTicks: Int64?) -> Int64? {
        guard quality.bites(sourceBitrate: sourceBitrate), let cap = quality.maxStreamingBitrate else { return sourceSize }
        return bytes(at: cap, runtimeTicks: runtimeTicks)
    }

    static func bytes(at bitrate: Int?, runtimeTicks: Int64?) -> Int64? {
        guard let bitrate, bitrate > 0, let runtimeTicks, runtimeTicks > 0 else { return nil }
        let (bytes, overflow) = Int64(bitrate / 8).multipliedReportingOverflow(by: runtimeTicks / 10_000_000)
        return overflow ? nil : bytes
    }

    static func refusesForSpace(estimate: Int64?, available: Int64?) -> Bool {
        guard let estimate, let available else { return false }
        return estimate + spaceHeadroom > available
    }

    static func failure(forStatus status: Int) -> DownloadFailure? {
        switch status {
        case 200..<300: nil
        case 401: .unauthorized
        case 400, 403: .notAllowed
        default: .server
        }
    }

    /// A write that ran out of disk arrives as a URL error with the POSIX or Cocoa cause underneath.
    nonisolated static func isDiskFull(_ error: NSError) -> Bool {
        if (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC))
            || (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isDiskFull) ?? false
    }

    /// The track a transcode keeps: the preferred language, else the default track, else the first.
    static func audioStreamIndex(preferredLanguage: String?, streams: [MediaStream]) -> Int? {
        let audio = streams.filter { $0.type == .audio }
        if let preferredLanguage,
           let match = audio.first(where: { sameLanguage($0.language, preferredLanguage) }) {
            return match.index
        }
        return (audio.first { $0.isDefault == true } ?? audio.first)?.index
    }

    static func authorizedRequest(url: URL, authorization: String) -> URLRequest {
        var request = URLRequest(url: strippingToken(url))
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    static func strippingToken(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        let kept = components.queryItems?.filter { !["api_key", "apikey"].contains($0.name.lowercased()) }
        components.queryItems = (kept?.isEmpty ?? true) ? nil : kept
        return components.url ?? url
    }

    private static func fileExtension(forContainer container: String?) -> String {
        let first = container?.split(separator: ",").first.map(String.init)?.lowercased() ?? "mkv"
        return first == "matroska" ? "mkv" : first
    }

    private static func sameLanguage(_ a: String?, _ b: String) -> Bool {
        PlayerViewModel.languagesMatch(a, b)
    }
}

extension PlaybackMediaSource {
    /// The same source with another stream list: the local file of a transcode carries fewer streams.
    func replacingStreams(_ streams: [MediaStream]) -> PlaybackMediaSource {
        PlaybackMediaSource(id: id, name: name, path: path, container: container, size: size, bitrate: bitrate,
                            supportsDirectPlay: supportsDirectPlay, supportsDirectStream: supportsDirectStream,
                            supportsTranscoding: supportsTranscoding, transcodingUrl: nil, mediaStreams: streams,
                            liveStreamId: nil, transcodeReasons: nil)
    }
}
