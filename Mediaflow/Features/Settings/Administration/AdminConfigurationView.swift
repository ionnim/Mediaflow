import SwiftUI

enum AdminConfigTab: String, CaseIterable {
    case general = "General", transcoding = "Transcoding", streaming = "Streaming", resume = "Resume playback"
    case trickplay = "Trickplay previews", recordings = "Recording settings"

    var route: String {
        switch self {
        case .general: "settings"
        case .transcoding: "playback/transcoding"
        case .streaming: "playback/streaming"
        case .resume: "playback/resume"
        case .trickplay: "playback/trickplay"
        case .recordings: "livetv/recordings"
        }
    }

    var resource: AdminResource {
        switch self {
        case .transcoding: .encoding
        case .recordings: .liveTV
        default: .configuration
        }
    }

    func fields(_ document: AdminJSON) -> [AdminField] {
        switch self {
        case .general:
            return [
                .init("ServerName", "Server name", .text),
                .init("QuickConnectAvailable", "Quick Connect"),
                .init("CachePath", "Cache folder", .directory),
                .init("MetadataPath", "Metadata folder", .directory),
                .init("LibraryScanFanoutConcurrency", "Parallel library scans (0 for automatic)", .number(0...2147483647)),
                .init("ParallelImageEncodingLimit", "Parallel image encodes (0 for automatic)", .number(0...2147483647))
            ]
        case .streaming:
            return [.init("RemoteClientBitrateLimit", "Remote bitrate limit in bit/s (0 for unlimited)", .number(0...2147250000))]
        case .resume:
            return [
                .init("MinResumePct", "Minimum progress (%)", .number(0...100)),
                .init("MaxResumePct", "Mark watched at (%)", .number(1...100)),
                .init("MinResumeDurationSeconds", "Minimum duration (seconds)", .number(0...2147483647)),
                .init("MinAudiobookResume", "Audiobook minimum elapsed minutes", .number(0...100)),
                .init("MaxAudiobookResume", "Audiobook minimum remaining minutes", .number(1...100))
            ]
        case .trickplay:
            return [
                .init("EnableHwAcceleration", "Hardware acceleration"),
                .init("EnableHwEncoding", "Hardware encoding"),
                .init("EnableKeyFrameOnlyExtraction", "Use keyframes only"),
                .init("ScanBehavior", "Scan behavior", .choice(["Blocking", "NonBlocking"])),
                .init("ProcessPriority", "Priority", .choice(["Idle", "BelowNormal", "Normal", "AboveNormal", "High"])),
                .init("Interval", "Frame interval (ms)", .number(1...2147483647)),
                .init("WidthResolutions", "Preview widths (px)", .widths),
                .init("TileWidth", "Tile columns", .number(1...1000)),
                .init("TileHeight", "Tile rows", .number(1...1000)),
                .init("JpegQuality", "JPEG quality", .number(1...100)),
                .init("Qscale", "Qscale", .number(2...31)),
                .init("ProcessThreads", "Threads", .number(0...1024))
            ]
        case .recordings:
            return [
                .init("GuideDays", "Days of guide data", .number(1...14)),
                .init("RecordingPath", "Recordings folder", .directory),
                .init("MovieRecordingPath", "Movies folder", .directory),
                .init("SeriesRecordingPath", "TV shows folder", .directory),
                .init("PrePaddingSeconds", "Start early (seconds)", .number(0...86400)),
                .init("PostPaddingSeconds", "Finish late (seconds)", .number(0...86400)),
                .init("SaveRecordingNFO", "Save recording NFO"),
                .init("SaveRecordingImages", "Save recording images")
            ]
        case .transcoding: return Self.transcoding(document)
        }
    }

    static let accelerators = ["none", "amf", "nvenc", "qsv", "vaapi", "rkmpp", "videotoolbox", "v4l2m2m"]

    static func codecs(_ hw: String) -> [String] {
        guard accelerators.contains(hw), hw != "none" else { return [] }
        if hw == "v4l2m2m" { return ["h264"] }
        var values = ["h264", "hevc", "vp9", "av1"]
        if hw != "videotoolbox" { values.append("mpeg2video") }
        if hw != "amf" { values.append("vp8") }
        if ["amf", "nvenc", "qsv", "vaapi"].contains(hw) { values.append("vc1") }
        if ["nvenc", "rkmpp"].contains(hw) { values.append("mpeg4") }
        if hw == "rkmpp" { values.append("mpeg1video") }
        return values
    }

    private static func transcoding(_ document: AdminJSON) -> [AdminField] {
        let hw = document["HardwareAccelerationType"].string
        var rows: [AdminField] = [.init("HardwareAccelerationType", "Acceleration method", .choice(accelerators))]
        if hw == "vaapi" { rows.append(.init("VaapiDevice", "VA-API device", .text)) }
        if hw == "qsv" { rows += [.init("QsvDevice", "QSV device", .text), .init("PreferSystemNativeHwDecoder", "Prefer native hardware decoder")] }
        if !codecs(hw).isEmpty && hw != "v4l2m2m" {
            rows.append(.init("EnableHardwareEncoding", "Hardware encoding"))
            if hw != "videotoolbox" {
                rows += [.init("EnableDecodingColorDepth10Hevc", "HEVC 10-bit"), .init("EnableDecodingColorDepth10Vp9", "VP9 10-bit")]
            }
            if ["nvenc", "qsv", "vaapi"].contains(hw) {
                rows += [.init("EnableDecodingColorDepth10HevcRext", "HEVC RExt 10-bit"),
                         .init("EnableDecodingColorDepth12HevcRext", "HEVC RExt 12-bit")]
            }
            if hw == "nvenc" { rows.append(.init("EnableEnhancedNvdecDecoder", "Enhanced NVDEC decoder")) }
            if ["vaapi", "qsv"].contains(hw) {
                rows += [.init("EnableIntelLowPowerH264HwEncoder", "Intel low-power H.264"),
                         .init("EnableIntelLowPowerHevcHwEncoder", "Intel low-power HEVC"),
                         .init("EnableVppTonemapping", "VPP tone mapping"),
                         .init("VppTonemappingBrightness", "VPP brightness", .number(0...100)),
                         .init("VppTonemappingContrast", "VPP contrast", .number(1...2, fractional: true))]
            }
            if hw == "videotoolbox" {
                rows.append(.init("EnableVideoToolboxTonemapping", "VideoToolbox tone mapping"))
            } else if hw != "rkmpp" {
                rows += [
                    .init("EnableTonemapping", "HDR tone mapping"),
                    .init("TonemappingAlgorithm", "Algorithm", .choice(["none", "clip", "linear", "gamma", "reinhard", "hable", "mobius", "bt2390"])),
                    .init("TonemappingMode", "Tone mapping mode", .choice(["auto", "max", "rgb", "lum", "itp"])),
                    .init("TonemappingRange", "Output range", .choice(["auto", "tv", "pc"])),
                    .init("TonemappingDesat", "Desaturation", .number(0...10000, fractional: true)),
                    .init("TonemappingPeak", "Peak", .number(0...10000, fractional: true)),
                    .init("TonemappingParam", "Tone mapping parameter", .number(0...10000, fractional: true))
                ]
            }
        }
        rows += [
            .init("AllowHevcEncoding", "Allow HEVC encoding"),
            .init("AllowAv1Encoding", "Allow AV1 encoding"),
            .init("EncodingThreadCount", "Encoding threads (−1 for automatic)", .number(-1...1024)),
            .init("TranscodingTempPath", "Temporary transcoding folder", .directory),
            .init("FallbackFontPath", "Fallback fonts folder", .directory),
            .init("EnableFallbackFont", "Use fallback fonts"),
            .init("EnableAudioVbr", "Variable audio bitrate"),
            .init("DownMixAudioBoost", "Downmix boost", .number(0.5...3, fractional: true)),
            .init("DownMixStereoAlgorithm", "Stereo downmix", .choice(["None", "Dave750", "NightmodeDialogue", "Rfc7845", "Ac4"])),
            .init("HlsAudioSeekStrategy", "HLS audio seeking", .choice(["TrimCopiedAudio", "TranscodeAudio"])),
            .init("MaxMuxingQueueSize", "Muxing queue size", .number(1...2147483647)),
            .init("EncoderPreset", "Encoder preset", .choice(["auto","placebo","veryslow","slower","slow","medium","fast","faster","veryfast","superfast","ultrafast"])),
            .init("H264Crf", "H.264 CRF", .number(0...51)), .init("H265Crf", "H.265 CRF", .number(0...51)),
            .init("DeinterlaceMethod", "Deinterlace method", .choice(["yadif","bwdif"])),
            .init("DeinterlaceDoubleRate", "Double frame rate"),
            .init("EnableSubtitleExtraction", "Extract subtitles"),
            .init("EnableThrottling", "Throttle transcoding"),
            .init("ThrottleDelaySeconds", "Throttle delay (seconds)", .number(10...3600)),
            .init("EnableSegmentDeletion", "Delete old segments"),
            .init("SegmentKeepSeconds", "Keep segments (seconds)", .number(10...3600))
        ]
        return rows.filter { document.fields[$0.id] != nil || ["TranscodingTempPath","FallbackFontPath","EncoderPreset"].contains($0.id) }
    }
}

struct AdminPlaybackView: View {
    let service: JellyfinAdministration

    var body: some View {
        AdminForm(service: service, title: adminText("Playback")) {
            Section(service.serverLabel) {
                ForEach([AdminConfigTab.transcoding, .streaming, .resume, .trickplay], id: \.self) { tab in
                    NavigationLink(adminText(tab.rawValue)) { AdminConfigurationView(service: service, tab: tab) }
                }
            }
        }
    }
}

struct AdminConfigurationView: View {
    let service: JellyfinAdministration
    let tab: AdminConfigTab
    @State private var languages: [AdminJSON] = []

    var body: some View {
        AdminPage(service, tab.resource, .general, title: adminText(tab.rawValue), route: tab.route) { model in
            let draft = Binding(get: { tab == .trickplay ? model.draft["TrickplayOptions"] : model.draft }, set: {
                if tab == .trickplay { model.draft["TrickplayOptions"] = $0 } else { model.draft = $0 }
            })
            let document = draft.wrappedValue
            let fields = tab.fields(document)
            if document.fields.isEmpty {
                Text(AdminFailure.unavailable.message)
            } else {
                if tab == .transcoding {
                    Section {
                        Text(adminText("Jellyfin reports configuration, not a GPU capability test. Check server drivers, hardware and FFmpeg before enabling acceleration."))
                            .font(.footnote).foregroundStyle(.secondary)
                        if !document["EncoderAppPathDisplay"].string.isEmpty {
                            LabeledContent("FFmpeg", value: document["EncoderAppPathDisplay"].string)
                        }
                    }
                }
                Section {
                    if tab == .general { languagePicker(model) }
                    AdminFields(service: service, draft: draft, fields: fields)
                }
                if tab == .transcoding { codecs(model) }
                if tab == .recordings {
                    Text(adminText("Use Jellyfin Web to manage the recording post-processor."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    let valid = fields.allSatisfy { $0.valid(document[$0.id]) } && validResume(document)
                    if !valid { Text(AdminFailure.invalid.message).foregroundStyle(.orange) }
                    Button(adminText("Save")) {
                        let action = AdminAction.configuration(tab.resource, original: model.original, draft: model.draft)
                        let paths = fields.filter { if case .directory = $0.kind { true } else { false } }
                            .filter { model.original[$0.id] != model.draft[$0.id] }
                        if !paths.isEmpty || model.original["HardwareAccelerationType"] != model.draft["HardwareAccelerationType"] {
                            let changes = (paths + fields.filter { $0.id == "HardwareAccelerationType" }).map {
                                adminText($0.label) + " → " + (model.draft[$0.id].string.isEmpty ? adminText("Default") : model.draft[$0.id].string)
                            }
                            model.confirm(adminText("Save"), object: changes.joined(separator: "\n"),
                                          effect: adminText("This affects all users. Select dedicated folders. Jellyfin may clear temporary files.")) {
                                model.perform(action)
                            }
                        } else { model.perform(action) }
                    }
                    .disabled(!model.dirty || !valid || model.blocked)
                    .accessibilityIdentifier("admin.configuration.save")
                    #if os(macOS)
                    .keyboardShortcut("s", modifiers: .command)
                    #endif
                    if model.dirty { Button(adminText("Discard edits")) { model.reset(model.original) } }
                }
            }
        }
    }

    private func validResume(_ doc: AdminJSON) -> Bool {
        tab != .resume || doc["MinResumePct"].int < doc["MaxResumePct"].int
    }

    private func languagePicker(_ model: AdminPageModel) -> some View {
        Picker(adminText("Display language"), selection: Binding(get: { model.draft["UICulture"].string },
               set: { model.draft["UICulture"] = .text($0) })) {
            if !languages.contains(where: { $0["Value"] == model.draft["UICulture"] }) {
                Text(model.draft["UICulture"].string).tag(model.draft["UICulture"].string)
            }
            ForEach(languages, id: \.name) { language in Text(language.name).tag(language["Value"].string) }
        }
        .task {
            languages = (try? await service.read(.init(path: "Localization/Options")).rows) ?? []
        }
    }

    @ViewBuilder private func codecs(_ model: AdminPageModel) -> some View {
        let options = AdminConfigTab.codecs(model.draft["HardwareAccelerationType"].string)
        if !options.isEmpty {
            Section(adminText("Hardware decoding")) {
                ForEach(options, id: \.self) { codec in
                    Toggle(codec.uppercased(), isOn: Binding(get: {
                        model.draft["HardwareDecodingCodecs"].rows.contains(.text(codec))
                    }, set: { selected in
                        var values = model.draft["HardwareDecodingCodecs"].rows.filter { $0 != .text(codec) }
                        if selected { values.append(.text(codec)) }
                        model.draft["HardwareDecodingCodecs"] = .array(values)
                    }))
                }
            }
        }
    }
}
