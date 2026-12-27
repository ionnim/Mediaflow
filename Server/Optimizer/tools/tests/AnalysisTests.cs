using System.Text.Json;
using Mediaflow.Optimizer;

int passed = 0;
void Require(bool condition, string name)
{
    if (!condition) throw new InvalidOperationException(name);
    passed++;
}

var scratch = Directory.CreateTempSubdirectory("optimizer-analysis-");
try
{
    var file = Path.Combine(scratch.FullName, "Кино (2020).mkv");
    File.WriteAllText(file, "fixture");
    var source = new Asset("1", "Кино", "2", "Фильмы", "movie", file,
        21L * 1024 * 1024 * 1024, "mkv", null, null, null, null, null, false, "en", null, 2, scratch.FullName);
    const string fixture = """
        {"format":{"duration":"7200","bit_rate":"24000000"},"streams":[
          {"codec_type":"video","codec_name":"mjpeg","disposition":{"attached_pic":1}},
          {"codec_type":"video","codec_name":"h264","width":1920,"height":1080,"bit_rate":"20000000"},
          {"codec_type":"audio","codec_name":"truehd","channels":8,"tags":{"language":"eng","title":"Atmos /private/not-for-report"}},
          {"codec_type":"audio","codec_name":"aac","channels":2,"tags":{"language":"ru"}},
          {"codec_type":"audio","codec_name":"ac3","tags":{"language":"fra"}},
          {"codec_type":"subtitle","codec_name":"subrip","tags":{"language":"und"},"disposition":{"forced":1,"hearing_impaired":1}}
        ]}
        """;
    using var probe = JsonDocument.Parse(fixture);
    var result = Analyzer.Evaluate(source, ["rus"], probe);
    Require(result.VideoCodec == "h264" && result.Width == 1920 && result.Height == 1080, "ignore cover art");
    Require(result.Summary!.Contains("Atmos?") && result.Summary.Contains("forced SDH")
        && result.Summary.Contains("Внешние субтитры ×2"), "special track roles");
    Require(result.Findings.Single(f => f.Category == "tracks").Detail.Contains("языков — 1"), "normalized language and original");
    Require(result.Findings.Single(f => f.Category == "video").Detail.Contains("10.1 ГиБ"), "video-only scenario");
    Require(result.Findings.Single(f => f.Category == "path").Detail.Contains("К/Кино (2020)/Кино (2020).mkv"), "relative preview");
    Require(result.Findings.Any(f => f.Category == "trailer"), "missing trailer");
    var report = JsonSerializer.Serialize(result);
    Require(!report.Contains(scratch.FullName) && !report.Contains("not-for-report"), "redaction");
    Require(result.Media is { Audio.Length: 3, Subtitles.Length: 1, ExternalSubtitles: 2, DurationSeconds: 7200 }
        && result.Media.Audio[0].Channels == 8 && result.Media.Audio[1].Language == "rus"
        && result.Media.Subtitles[0].Flags.Contains("forced"), "structured media");
    Require(result.Dubbing?.State == "unknown", "language alone is not a dub");
    var dubSource = source with { Kind = "episode", OriginalLanguage = "en" };
    AnalysisResult Audio(string streams, string language = "ru")
    {
        using var doc = JsonDocument.Parse("{\"streams\":[" + streams + "]}");
        return Analyzer.Evaluate(dubSource, ["eng", "ru"], doc, language);
    }
    const string first = """{"codec_type":"audio","index":2,"tags":{"language":"eng"},"disposition":{"default":1}}""";
    const string second = """{"codec_type":"audio","index":7,"tags":{"language":"ru-RU","title":"DUB | /private/not-for-report"}}""";
    const string sub = """{"codec_type":"subtitle","tags":{"language":"rus","title":"Дубляж"}}""";
    var later = Audio(string.Join(",", first, sub, second));
    Require(later.Dubbing is { State: "later", Position: 2, Language: "rus", DefaultPositions: [1] }
        && later.Findings.Single(f => f.Category == "tracks").Detail.Contains("№2"), "audio order without video or subtitles");
    Require(!JsonSerializer.Serialize(later).Contains("not-for-report"), "do not leak dubbing title");
    Require(Audio(second + "," + first).Dubbing is { State: "present", Position: 1, DefaultPositions: [2] },
        "physical order differs from default");
    Require(Audio(first + "," + sub).Dubbing?.State == "absent", "subtitles do not count as dubs");
    Require(Audio(first, "eng").Dubbing?.State == "original", "preferred language is original");
    Require(Audio(second.Replace("DUB", "Дублированный")).Dubbing?.State == "present", "Russian title");
    Require(Audio(second.Replace("DUB", "Дубляж")).Dubbing?.State == "present", "Russian dub");
    Require(Audio(second.Replace("DUB", "Dubbed")).Dubbing?.State == "present", "English title");
    Require(Audio(second.Replace("DUB", "не дубляж")).Dubbing?.State == "unknown", "negative title");
    Require(Audio(second.Replace("DUB", "MVO")).Dubbing?.State == "absent", "voiceover is not a dub");
    Require(Audio(second.Replace("ru-RU", "und")).Dubbing?.State == "unknown", "unknown language");
    Require(Audio(second.Replace("DUB", "комментарий DUB")).Dubbing?.State == "absent", "commentary is not a dub");
    Require(Audio(second.Replace("DUB", "тифлокомментарий")).Dubbing?.State == "absent", "audio description");
    Require(Audio("""{"codec_type":"audio","tags":{"language":"rus"},"disposition":{"dub":1}}""")
        .Dubbing is { State: "present", Position: 1, DefaultPositions.Length: 0 }, "explicit dub flag");
    var hdr = Analyzer.Evaluate(source with { Hdr = "DOVIWithHDR10" }, ["ru"], probe);
    Require(hdr.Findings.Single(f => f.Category == "video").Detail.Contains("Dolby Vision"), "protect Dolby Vision");
    var trailer = Analyzer.Evaluate(source with { Kind = "trailer" }, ["ru"], probe);
    Require(trailer.Findings.Single(f => f.Category == "trailer").Detail.Contains("96 МиБ")
        && !trailer.Findings.Any(f => f.Category is "path" or "video"), "isolated trailer checks");
    var disc = await Analyzer.InspectAsync(source with { Kind = "disc" }, null, [], default);
    Require(disc.Findings.Single().Category == "disc", "disc without probing");
    var fallback = await Analyzer.InspectAsync(source with { Path = file + ".m3u8", Kind = "episode" }, null, [], default);
    Require(fallback.Findings.Single().Category == "probe", "metadata-only fallback");
    Require(fallback.Media?.Audio == null && fallback.Dubbing?.State == "unknown" &&
        disc.Dubbing?.State == "unknown", "unprobed media cannot establish absence");
    using var cancelled = new CancellationTokenSource();
    cancelled.Cancel();
    try { await Analyzer.InspectAsync(source, null, [], cancelled.Token); throw new Exception("ignored cancellation"); }
    catch (OperationCanceledException) { passed++; }
    var parent = Directory.CreateDirectory(Path.Combine(scratch.FullName, "К", "Кино (2020)"));
    var canonical = Path.Combine(parent.FullName, "Кино (2020) - 1080p.mkv");
    File.WriteAllText(canonical, "fixture");
    File.WriteAllText(Path.Combine(parent.FullName, "movie.nfo"), "fixture");
    var version = Analyzer.Evaluate(source with { Path = canonical, HasLocalTrailer = true }, [], probe);
    Require(!version.Findings.Any(f => f.Category is "path" or "trailer"), "version with movie.nfo");

    // Optional real ffprobe and a synthetic H.264 + AAC MP4, supplied by the test harness.
    if (args.Length >= 2)
    {
        var executable = Path.GetFullPath(args[0]);
        var tiny = new FileInfo(Path.GetFullPath(args[1]));
        var media = source with { Kind = "episode", Path = tiny.FullName, Container = null, SizeBytes = tiny.Length };
        var inspected = await Analyzer.InspectAsync(media, executable, ["ru"], default);
        Require(inspected.VideoCodec == "h264" && inspected.Container == "mp4" && inspected.Summary!.Contains("aac"), "ffprobe MP4");
        Require(await AnalysisProbe.ReadAsync(executable, "https://example.invalid/video.mp4", default) == null, "reject URL");
        Require(await AnalysisProbe.ReadAsync(executable, file + ".m3u8", default) == null, "reject playlist");
        Require(await AnalysisProbe.ReadAsync(executable, file, default) == null, "reject invalid media");
        if (args.Length >= 3)
        {
            var ffmpeg = Path.GetFullPath(args[2]);
            using var input = await AnalysisProbe.ReadAsync(executable, tiny.FullName, default, true, "mov");
            var streams = Analyzer.TrailerStreams(input, null);
            var otherTrack = streams.Audio[0] with { Index = 2, Disposition = "0" };
            var multiple = streams with { Audio = [streams.Audio[0], otherTrack] };
            var onlySecond = new TrailerChoice(new("h264", "compact", "cpu"), [2], [], "copy");
            Require(TrailerEncoding.OutputFlags(multiple, onlySecond, "mov").Audio[1].Disposition == "default", "MP4 default");
            Require(TrailerEncoding.OutputFlags(multiple, onlySecond, "matroska").Audio[1].Disposition == "0", "MKV flag preserved");
            Require(TrailerEncoding.Dimensions(streams with { Width = 3840, Height = 2160 }) == (1920,1080), "1080p ceiling");
            foreach (var range in new[] { "HDR10", "Dolby Vision", "HLG" })
            {
                try { Analyzer.TrailerStreams(input, range); throw new InvalidOperationException("accepted HDR"); }
                catch (TrailerError) { passed++; }
            }
            foreach (var target in args.Length == 3 ? new[] { "h264", "hevc" } : args[3..])
            {
                var parts = target.Split(':');
                var settings = new TrailerProfile(parts[0], "balanced", parts.Length == 1 ? "cpu" : parts[1]);
                var choice = new TrailerChoice(settings, [streams.Audio[^1].Index],
                    streams.Subtitles.Length == 0 ? [] : [streams.Subtitles[^1].Index], "aac");
                TrailerEncoding.Validate(choice, streams);
                var planned = TrailerEncoding.OutputFlags(streams, choice, "mov");
                var destination = Path.Combine(scratch.FullName, "Копия-" + target.Replace(':', '-') + ".part");
                await TrailerEncoding.TestAsync(ffmpeg, settings, default);
                await TrailerEncoding.EncodeAsync(ffmpeg, tiny.FullName, destination, "mov", planned, choice,
                    512000000, _ => { }, default);
                using var output = await AnalysisProbe.ReadAsync(executable, destination, default, true, "mov");
                var encoded = Analyzer.TrailerStreams(output, null);
                TrailerEncoding.Verify(planned, encoded, choice);
                await TrailerEncoding.DecodeAsync(ffmpeg, destination, "mov", default);
                var bytes = File.ReadAllBytes(destination);
                Require(bytes.AsSpan().IndexOf("moov"u8) is var pos && pos > 0 && pos < bytes.AsSpan().IndexOf("mdat"u8),
                    "MP4 faststart");
                Require(settings.Codec != "hevc" || bytes.AsSpan().IndexOf("hvc1"u8) > 0, "Apple HEVC tag");
                try { TrailerEncoding.Verify(planned, encoded with { Frames = 1 }, choice); throw new InvalidOperationException("short output"); }
                catch (TrailerError) { passed++; }
                Console.WriteLine($"PASS {target}: MP4, AAC stereo, faststart, ffprobe and full decode.");
            }
        }
    }
    Require(File.ReadAllText(file) == "fixture" && File.ReadAllText(canonical) == "fixture", "unchanged media");
    Console.WriteLine($"Passed {passed} analysis checks.");
}
finally { scratch.Delete(recursive: true); }
