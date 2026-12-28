using System.Text.Json;
using Mediaflow.Optimizer;

int passed = 0;
var rules = TrailerSelection.Normalize(new TrailerRules(new("hevc", "visual", "cpu"), ["ru", "eng"],
    ["rus"], "first", "languages", "fallback", "copy", PreferDub: true));
TrackInfo TaggedTrack(string? lang, params string[] flags) => new(lang, "aac", 2, null, flags);
void Require(bool condition, string name)
{
    if (!condition) throw new InvalidOperationException(name);
    passed++;
}

// An open HTTP stream can consume the host's deadline before it reaches StopAsync.
using (var stopping = new CancellationTokenSource())
using (var deadline = new CancellationTokenSource())
{
    var pending = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var late = new TaskCompletionSource<Exception>(TaskCreationOptions.RunContinuationsAsynchronously);
    int calls = 0;
    var shutdown = new OptimizerShutdown(() => { calls++; return pending.Task; }, error => late.TrySetResult(error));
    shutdown.Register(stopping.Token);
    Require(calls == 0, "no work before shutdown");
    stopping.Cancel();
    Require(calls == 1, "stop starts before StopAsync");
    var wait = shutdown.WaitAsync(deadline.Token);
    Require(!wait.IsCompleted, "allow pending work to finish");
    deadline.Cancel();
    await wait.WaitAsync(TimeSpan.FromSeconds(2));
    Require(!pending.Task.IsCompleted, "deadline ends only the host wait");
    var failure = new IOException("fixture");
    pending.SetException(failure);
    Require(await late.Task.WaitAsync(TimeSpan.FromSeconds(2)) == failure, "late failure remains visible");
    try { await shutdown.WaitAsync(deadline.Token); throw new Exception("worker failure was hidden"); }
    catch (IOException ex) when (ex == failure) { passed++; }
    Require(calls == 1, "repeated stop signals only once");
}
{
    var expired = new CancellationToken(true);
    var finishing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    int calls = 0;
    var direct = new OptimizerShutdown(() => { calls++; return finishing.Task; }, _ => throw new Exception("unexpected failure"));
    await direct.WaitAsync(expired).WaitAsync(TimeSpan.FromSeconds(2));
    Require(calls == 1, "already expired direct StopAsync still signals work");
    finishing.SetResult();
    await direct.WaitAsync(default);
    Require(calls == 1, "normal cleanup can be awaited again");
    using var other = new CancellationTokenSource();
    other.Cancel();
    var unexpected = new OptimizerShutdown(() => Task.FromCanceled(other.Token), _ => { });
    try { await unexpected.WaitAsync(expired); throw new Exception("unrelated cancellation was hidden"); }
    catch (OperationCanceledException ex) when (ex.CancellationToken == other.Token) { passed++; }
}

var mix = TrailerSelection.Choose(rules, [TaggedTrack(null), TaggedTrack("rus"), TaggedTrack("eng"), TaggedTrack("rus","дубляж")],
    [TaggedTrack("eng"), TaggedTrack("rus"), TaggedTrack("eng","forced"), TaggedTrack(null)], "hevc");
Require(mix.Audio.SequenceEqual([2,3]) && mix.Subtitles.SequenceEqual([1,2,3]) && mix.CopyVideo, "dub and protected captions");
Require(TrailerSelection.Choose(rules, [TaggedTrack(null), TaggedTrack(null)], [], "h264").Audio.SequenceEqual([0]), "only first und");
Require(TrailerSelection.Choose(rules, [TaggedTrack("eng"), TaggedTrack(null), TaggedTrack(null)], [], "h264").Audio.SequenceEqual([0,1]), "keep und when primary language missing");
Require(TrailerSelection.Choose(rules with { UnknownAudio = "review" }, [TaggedTrack("rus"), TaggedTrack(null)], [], "h264").Skip != null, "uncertain audio for review");
Require(TrailerSelection.Choose(rules with { AudioPolicy = "preferred" }, [TaggedTrack("eng"), TaggedTrack("rus")], [], "h264").Audio.SequenceEqual([1]), "one by priority");
Require(TrailerSelection.Choose(rules with { AudioPolicy = "all" }, [TaggedTrack("rus"), TaggedTrack("rus"), TaggedTrack("fra")], [], "h264").Audio.SequenceEqual([0,1]), "all matching");
var special = TrailerSelection.Choose(rules, [TaggedTrack("rus"), TaggedTrack("fra","AD"), TaggedTrack("spa","оригинал")],
    [TaggedTrack("spa","SDH"), TaggedTrack("fra")], "h264");
Require(special.Audio.SequenceEqual([0,1,2]) && special.Subtitles.SequenceEqual([0]), "protect AD, original audio and SDH");
Require(TrailerSelection.Choose(rules with { SubtitlePolicy = "forced" }, [], [TaggedTrack("rus"), TaggedTrack("eng","forced")], "h264").Subtitles.SequenceEqual([1]), "forced only");
Require(TrailerSelection.Choose(rules, [TaggedTrack("fra")], [], "h264").Skip != null, "never strip last audio");
Require(TrailerSelection.Choose(rules, [TaggedTrack("rus")], [], "hevc").Skip != null, "skip matching trailer");
Require(TrailerSelection.Choose(rules, [TaggedTrack("eng","комментарий")], [], "h264").Skip != null, "no commentary only");
Require(TrailerSelection.Choose(rules with { AudioMode = "aac" }, [TaggedTrack("eng","Atmos?")], [], "hevc").Skip != null, "protect immersive audio");
Require(!new QualityScore(100, .999, .960, .92, 1).Passed && !new QualityScore(100, .99, .98, .6, 2).Passed, "bad frames despite high mean");
foreach (var (side, expected) in new[] { (480, "18"), (720, "19"), (1080, "20"), (2160, "23") })
{
    var parameters = new List<string>();
    TrailerEncoding.Visual(parameters, new("hevc", "visual", "nv0"), side, 1);
    Require(parameters[parameters.IndexOf("-cq")+1] == expected && parameters.Contains("p7") &&
        parameters.Contains("hq") && parameters.Contains("-temporal-aq") && !parameters.Contains("-maxrate"), "NVENC CQ by resolution");
}
var preferred = new TrailerProfile("hevc", "optimal", "cpu");
var normal = SmartPreset.Find(preferred)!;
Require(!rules.AllowPlayback && !new TrailerRequest("trailer").AllowPlayback, "playback override defaults off");
Require(TrailerSelection.Normalize(rules with { AllowPlayback = true }).AllowPlayback, "explicit queue permission");
var quiet = new List<string>();
TrailerEncoding.Adaptive(quiet,preferred,1000000,true);
Require(quiet.Contains("pools=1:frame-threads=1:log-level=error"), "reduced HEVC workers");
quiet.Clear();
TrailerEncoding.Visual(quiet,preferred with { Codec="av1" },720,1,true);
Require(quiet.Contains("lp=1"), "reduced AV1 workers");
Require(SmartPreset.Find(new("hevc", "visual", "cpu")) == null, "previous jobs keep original policy");
Require(SmartPreset.Presets.Select(x => x.Target).SequenceEqual([15,25,40]), "only three smart presets");
Require(normal.Accept(new(60,.991,.985,.965,1,95)) && !normal.Accept(new(60,.991,.985,.965,1,94)), "VMAF threshold");
Require(!normal.Accept(new(60,.991,.965,.91,1,99)) && !normal.Accept(new(60,.991,.982,.87,3)), "reject local damage");
using (var scores = new MemoryStream("""{"frames":[{"frameNum":0,"metrics":{"vmaf":93}},{"frameNum":1,"metrics":{"vmaf":99}}]}"""u8.ToArray()))
{
    Require(TrailerEncoding.VmafScore(scores, 2) == 96, "read VMAF by frame");
    scores.Position = 0;
    try { TrailerEncoding.VmafScore(scores, 3); throw new InvalidOperationException("accepted short VMAF report"); }
    catch (TrailerError) { passed++; }
}
var example = new TrailerMedia("h264",1920,1080,120,3000,[],[]);
var smartChoice = new TrailerChoice(preferred, [], [], "copy");
var costs = SavingsPlan.Create(normal,smartChoice,example,25650000,23730000,1920000,0);
Require(costs.SourceVideoRate == 1582000 && costs.VideoRate == 1154500, "subtract 128k AAC from 1.71Mbps total");
Require(costs.Fits(23085000) && !costs.Fits(23085001) && !costs.Fits(25650001), "size recommendation");
var pass = new QualityScore(3000,.99,.98,.95,1,97);
var encode = new SmartAttempt(1,"hevc","cpu",false,costs.VideoRate);
TrailerReview? Assess(long size, QualityScore? score) => normal.Assess(costs,encode,score,costs.OriginalBytes,size);
Require(Assess(23085000,pass) == null, "exact 10% qualifies");
TrailerReview? Selected(string mode, QualityScore? result, long size = 18000000)
    => normal.Assess(costs,encode,result,costs.OriginalBytes,size,mode);
var onlyVmaf = pass with { Mean=null, P05=null, Minimum=null };
var onlySsim = pass with { Vmaf=null };
Require(Selected("none",null) == null && Selected("none",null,26000000) == new TrailerReview(true,false), "manual keeps size guard");
Require(Selected("vmaf",onlyVmaf) == null && Selected("vmaf",onlyVmaf with { Vmaf=94 }) == new TrailerReview(false,true), "VMAF alone");
Require(Selected("ssim",onlySsim) == null && Selected("ssim",onlySsim with { Minimum=.80 }) == new TrailerReview(false,true), "SSIM alone");
Require(Selected("both",pass) == null && Selected("both",pass with { Vmaf=85 }) != null, "both requested");
var both = new MetricSupport(true,true);
Require(both.Select("none") == new MetricSupport(false,false) && both.Select("ssim") == new MetricSupport(true,false)
    && both.Select("vmaf") == new MetricSupport(false,true) && both.Select(null) == both, "independent choices");
try { new MetricSupport(true,false).Select("vmaf"); throw new InvalidOperationException("VMAF silently skipped"); }
catch (TrailerResourceError) { passed++; }
foreach (var (mode, report) in new (string,QualityScore?)[]{ ("ssim",null), ("vmaf",onlySsim), ("both",onlyVmaf),
    ("both",onlySsim), ("none",pass), ("vmaf",pass), ("ssim",onlySsim with { Minimum=null }) })
{
    try { Selected(mode,report); throw new InvalidOperationException("accepted mismatched quality evidence"); }
    catch (TrailerError) { passed++; }
}
Require(Assess(23085001,pass) == new TrailerReview(true,false), "too little savings");
Require(Assess(26000000,pass) == new TrailerReview(true,false), "larger candidate");
Require(Assess(18000000,pass with { Vmaf=94 }) == new TrailerReview(false,true), "quality alone");
Require(Assess(25650000,pass with { P05=.95 }) == new TrailerReview(true,true), "both warnings");
Require(normal.Assess(costs with { TryCopy=true },encode with { Copy=true },null,costs.OriginalBytes,26000000)
    == new TrailerReview(true,false), "lossless remux needs no frame comparison");
foreach (var incomplete in new QualityScore?[] { null, pass with { Frames=0 }, pass with { Attempt=2 } })
{
    try { Assess(27000000,incomplete); throw new InvalidOperationException("offered invalid result"); }
    catch (TrailerError) { passed++; }
}
Require(costs.NextRate(costs.VideoRate,26000000,true) < costs.VideoRate &&
        costs.NextRate(costs.VideoRate,19500000,false) > costs.VideoRate &&
        costs.NextRate(costs.VideoRate,26000000,false) == 0, "adjust for actual result");
var smartNv = new List<string>();
TrailerEncoding.Adaptive(smartNv, preferred with { Device="nv0" }, costs.VideoRate);
Require(smartNv.Contains("fullres") && smartNv.Contains("1154500") && !smartNv.Contains("2000k") &&
        smartNv.Contains("p7") && smartNv.Contains("-rc-lookahead"), "adaptive NVENC rate and multipass");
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
            var measured = await TrailerEncoding.BudgetAsync(executable,tiny.FullName,"mov",tiny.Length,streams,
                smartChoice with { Audio = [streams.Audio[0].Index] }, default);
            Require(measured.VideoBytes > 0 && measured.TrackBytes > 0 && measured.VideoBytes + measured.TrackBytes <= tiny.Length, "packet sizes");
            var removedTrack = smartChoice with { Audio = [streams.Audio[0].Index] };
            Require(SavingsPlan.Create(normal,removedTrack,multiple,10000000,7000000,1000000,25000).TryCopy &&
                !SavingsPlan.Create(normal,removedTrack with { Profile = preferred with { PreferCopy = false } },
                    multiple,10000000,7000000,1000000,25000).TryCopy, "optional stream preservation");
            Require(TrailerEncoding.Dimensions(multiple with { Width = 3840, Height = 2160 }, removedTrack) == (3840,2160),
                "smart modes never downscale");
            var onlySecond = new TrailerChoice(new("h264", "compact", "cpu"), [2], [], "copy");
            Require(TrailerEncoding.OutputFlags(multiple, onlySecond, "mov").Audio[1].Disposition == "default", "MP4 default");
            Require(TrailerEncoding.OutputFlags(multiple, onlySecond, "matroska").Audio[1].Disposition == "0", "MKV flag preserved");
            Require(TrailerEncoding.Dimensions(streams with { Width = 3840, Height = 2160 }) == (1920,1080), "1080p ceiling");
            Require(TrailerEncoding.Dimensions(streams with { Width = 3840, Height = 2160 },
                onlySecond with { Profile = rules.Profile }) == (3840,2160), "visual keeps resolution");
            foreach (var range in new[] { "HDR10", "Dolby Vision", "HLG" })
            {
                try { Analyzer.TrailerStreams(input, range); throw new InvalidOperationException("accepted HDR"); }
                catch (TrailerError) { passed++; }
            }
            foreach (var target in args.Length == 3 ? new[] { "h264", "hevc" } : args[3..])
            {
                var parts = target.Split(':');
                var settings = new TrailerProfile(parts[0], parts.Length < 3 ? "balanced" : parts[2], parts.Length == 1 ? "cpu" : parts[1]);
                var choice = new TrailerChoice(settings, [streams.Audio[^1].Index],
                    streams.Subtitles.Length == 0 ? [] : [streams.Subtitles[^1].Index], "aac");
                TrailerEncoding.Validate(choice, streams);
                var planned = TrailerEncoding.OutputFlags(streams, choice, "mov");
                var destination = Path.Combine(scratch.FullName, "Копия-" + target.Replace(':', '-') + ".part");
                await TrailerEncoding.TestAsync(ffmpeg, settings, default);
                var rate = SmartPreset.Find(settings) == null ? 0 :
                    (await TrailerEncoding.BudgetAsync(executable,tiny.FullName,"mov",tiny.Length,streams,choice,default)).VideoRate;
                await TrailerEncoding.EncodeAsync(ffmpeg, tiny.FullName, destination, "mov", planned, choice,
                    512000000, _ => { }, default, rate: rate);
                using var output = await AnalysisProbe.ReadAsync(executable, destination, default, true, "mov");
                var encoded = Analyzer.TrailerStreams(output, null);
                TrailerEncoding.Verify(planned, encoded, choice);
                await TrailerEncoding.DecodeAsync(ffmpeg, destination, "mov", default);
                var filters = await TrailerEncoding.FiltersAsync(ffmpeg, default);
                Require(filters.Ssim, "SSIM is available in test FFmpeg");
                bool vmaf = filters.Vmaf;
                var score = await TrailerEncoding.CompareAsync(ffmpeg, tiny.FullName, destination, "mov", streams.Frames, 1, _ => { }, default, vmaf);
                Require(vmaf == score.Vmaf.HasValue, "VMAF only when the filter exists");
                if (vmaf)
                {
                    var separate = await TrailerEncoding.CompareAsync(ffmpeg, tiny.FullName, destination, "mov", streams.Frames,
                        1, _ => { }, default, vmaf:true, ssim:false);
                    Require(separate.Mean == null && separate.P05 == null && separate.Minimum == null &&
                        separate.Vmaf == score.Vmaf, "VMAF alone matches combined filter");
                    Console.WriteLine("PASS separate VMAF filter");
                }
                Require(score.Frames == streams.Frames && score.Mean > 0, "SSIM all frames");
                Console.WriteLine($"SSIM {target} mean {score.Mean:F4}, p05 {score.P05:F4}, min {score.Minimum:F4}, passed {score.Passed}, size {new FileInfo(destination).Length}");
                if (!score.Passed && settings.Quality == "visual")
                {
                    var retry = destination + ".retry";
                    await TrailerEncoding.EncodeAsync(ffmpeg, tiny.FullName, retry, "mov", planned, choice, 512000000, _ => { }, default, 2);
                    var again = await TrailerEncoding.CompareAsync(ffmpeg, tiny.FullName, retry, "mov", streams.Frames, 2, _ => { }, default);
                    Require(again.Attempt == 2 && again.Frames == score.Frames, "bounded retry");
                    Console.WriteLine($"SSIM retry {target} mean {again.Mean:F4}, p05 {again.P05:F4}, min {again.Minimum:F4}, passed {again.Passed}, size {new FileInfo(retry).Length}");
                }
                if (args.Length == 3) Require(score.Passed, "synthetic constant colour stays close");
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
