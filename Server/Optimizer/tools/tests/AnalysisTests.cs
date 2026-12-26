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
    var hdr = Analyzer.Evaluate(source with { Hdr = "DOVIWithHDR10" }, ["ru"], probe);
    Require(hdr.Findings.Single(f => f.Category == "video").Detail.Contains("Dolby Vision"), "protect Dolby Vision");
    var trailer = Analyzer.Evaluate(source with { Kind = "trailer" }, ["ru"], probe);
    Require(trailer.Findings.Single(f => f.Category == "trailer").Detail.Contains("96 МиБ")
        && !trailer.Findings.Any(f => f.Category is "path" or "video"), "isolated trailer checks");
    var disc = await Analyzer.InspectAsync(source with { Kind = "disc" }, null, [], default);
    Require(disc.Findings.Single().Category == "disc", "disc without probing");
    var fallback = await Analyzer.InspectAsync(source with { Path = file + ".m3u8", Kind = "episode" }, null, [], default);
    Require(fallback.Findings.Single().Category == "probe", "metadata-only fallback");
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
    if (args.Length == 2)
    {
        var executable = Path.GetFullPath(args[0]);
        var tiny = new FileInfo(Path.GetFullPath(args[1]));
        var media = source with { Kind = "episode", Path = tiny.FullName, Container = null, SizeBytes = tiny.Length };
        var inspected = await Analyzer.InspectAsync(media, executable, ["ru"], default);
        Require(inspected.VideoCodec == "h264" && inspected.Container == "mp4" && inspected.Summary!.Contains("aac"), "ffprobe MP4");
        Require(await AnalysisProbe.ReadAsync(executable, "https://example.invalid/video.mp4", default) == null, "reject URL");
        Require(await AnalysisProbe.ReadAsync(executable, file + ".m3u8", default) == null, "reject playlist");
        Require(await AnalysisProbe.ReadAsync(executable, file, default) == null, "reject invalid media");
    }
    Require(File.ReadAllText(file) == "fixture" && File.ReadAllText(canonical) == "fixture", "unchanged media");
    Console.WriteLine($"Passed {passed} analysis checks.");
}
finally { scratch.Delete(recursive: true); }
