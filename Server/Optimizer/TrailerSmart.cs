using System.Globalization;
using System.Text.Json;

namespace Mediaflow.Optimizer;

// Only local trailer jobs can reach this policy. Previous profile IDs retain their old behaviour.
internal sealed record SmartPreset(string Id, int Target, double Mean, double P05, double Minimum, double Vmaf)
{
    internal static readonly SmartPreset[] Presets =
    [
        new("careful", 15, .990, .980, .930, 97),
        new("optimal", 25, .985, .970, .900, 95),
        new("economy", 40, .975, .955, .880, 92)
    ];

    internal const int MinSavings = 10;
    internal const int MaxAttempts = 3;
    internal const string Known = "Вы уже оставили оригинал при этих настройках. Для повтора откройте трейлер отдельно.";
    internal static SmartPreset? Find(TrailerProfile profile) => Array.Find(Presets, p => p.Id == profile.Quality);
    internal bool Accept(QualityScore score) => score.Frames > 0 &&
        (score.Mean != null ? score.Mean >= Mean && score.P05 >= P05 && score.Minimum >= Minimum :
            score.P05 == null && score.Minimum == null && score.Vmaf != null) &&
        (score.Vmaf == null || score.Vmaf >= Vmaf);

    private static bool Evidence(string? metrics, QualityScore? score, SmartAttempt attempt)
    {
        if (attempt.Copy || metrics == "none") return score == null;
        if (score == null || score.Frames <= 0 || score.Attempt != attempt.Number) return false;
        bool ssim = metrics != "vmaf";
        return score.Mean.HasValue == ssim && score.P05.HasValue == ssim && score.Minimum.HasValue == ssim &&
            (metrics == null || score.Vmaf.HasValue == (metrics is "both" or "vmaf"));
    }

    // Called after full verification and again just before a swap. Missing evidence is
    // a hard failure. Only measured savings and perceptual scores can be overridden.
    internal TrailerReview? Assess(SavingsPlan? plan, SmartAttempt? attempt, QualityScore? score,
        long original, long result, string? metrics = null)
    {
        if (plan == null || plan.OriginalBytes != original || plan.LimitBytes != original * (100 - MinSavings) / 100 ||
            result <= 0 || attempt == null || (attempt.Copy && !plan.TryCopy) || !Evidence(metrics, score, attempt))
            throw new TrailerError("Недостаточно данных проверки. Создайте копию заново.");
        bool size = !plan.Fits(result);
        bool quality = score != null && !Accept(score);
        return size || quality ? new(size, quality) : null;
    }
}

internal sealed record TrailerReview(bool Size, bool Quality);
internal sealed record SmartAttempt(int Number, string Codec, string Device, bool Copy, int VideoRate);
internal sealed record SavingsPlan(long OriginalBytes, long VideoBytes, long TrackBytes, long OverheadBytes,
    double Seconds, long TargetBytes, long LimitBytes, int SourceVideoRate, int VideoRate, bool TryCopy, bool CopyOnly)
{
    internal static SavingsPlan Create(SmartPreset preset, TrailerChoice choice, TrailerMedia media,
        long size, long video, long kept, long overhead)
    {
        long target = size * (100 - preset.Target) / 100;
        long limit = size * (100 - SmartPreset.MinSavings) / 100;
        long rest = kept + overhead;
        bool copyOnly = choice.CopyVideo;
        bool remap = choice.Audio.Length != media.Audio.Length || choice.Subtitles.Length != media.Subtitles.Length ||
            (choice.AudioMode == "aac" && choice.Audio.Length != 0);
        // Keep the source codec only with explicit permission in the profile.
        bool tryCopy = copyOnly || (choice.Profile.PreferCopy && remap && media.Codec is "h264" or "hevc"
            && video + rest <= limit);
        int rate = Rate(Math.Min(video, target - rest), media.Seconds);
        if (rate < 16000) rate = Rate(Math.Min(video, limit - rest), media.Seconds);
        return new(size, video, kept, overhead, media.Seconds, target, limit, Rate(video, media.Seconds), rate, tryCopy, copyOnly);
    }

    private static int Rate(long bytes, double seconds) => (int)Math.Clamp(Math.Floor(bytes * 8d / seconds), 0, int.MaxValue);
    internal bool Fits(long bytes) => bytes > 0 && bytes <= LimitBytes;

    // Feedback from the measured file includes muxing overhead and variable audio.
    // Aim below the acceptance boundary to leave some headroom on the final pass.
    internal int NextRate(int previous, long actual, bool good)
    {
        double fixedBytes = TrackBytes + OverheadBytes;
        if (previous <= 0 || actual <= fixedBytes || fixedBytes >= LimitBytes) return 0;
        if (!good && !Fits(actual)) return 0;
        double factor = good ? (TargetBytes - fixedBytes) / (actual - fixedBytes)
            : (LimitBytes - fixedBytes) / (actual - fixedBytes);
        if (!good && factor < 1.015) return 0;
        double step = good ? Math.Clamp(factor, .45, .94) : Math.Min(factor * .995, 1.23);
        int rate = (int)Math.Min(SourceVideoRate, previous * step);
        return rate < 16000 || rate == previous ? 0 : rate;
    }
}

internal static partial class TrailerEncoding
{
    // Packet sizes, not nominal format/stream bitrates. MKV often has no stream bit_rate.
    // No JSON packet array in memory, no subtitle text, payload or filenames in the output.
    internal static async Task<SavingsPlan> BudgetAsync(string probe, string path, string format, long size,
        TrailerMedia media, TrailerChoice choice, CancellationToken token)
    {
        const string failure = "Не удалось измерить размер видеопотока и выбранных дорожек.";
        var preset = SmartPreset.Find(choice.Profile) ?? throw new TrailerError(failure);
        var bytes = new Dictionary<int, long>();
        var counts = new Dictionary<int, int>();
        var args = new List<string> { "-v", "error", "-protocol_whitelist", "file", "-max_alloc", "67108864",
            "-max_streams", "128", "-threads", "1", "-f", format, "-show_entries", "packet=stream_index,size",
            "-of", "csv=p=0", "-i", path };
        await RunAsync(probe, args, 120, null, token, failure, line =>
        {
            if (string.IsNullOrWhiteSpace(line)) return;
            var parts = line.Split(',', 3);
            if (parts.Length < 2 || !int.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out var index)
                || index >= 128 || !int.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out var length))
                throw new TrailerError(failure);
            counts[index] = counts.GetValueOrDefault(index) + 1;
            bytes[index] = bytes.GetValueOrDefault(index) + length;
        }).ConfigureAwait(false);
        var tracks = media.Audio.Concat(media.Subtitles).ToArray();
        if (tracks.Any(t => counts.GetValueOrDefault(t.Index) != t.Packets)) throw new TrailerError(failure);
        var videoIds = bytes.Keys.Except(tracks.Select(t => t.Index)).ToArray();
        if (videoIds.Length != 1 || counts[videoIds[0]] != media.Frames || bytes[videoIds[0]] <= 0)
            throw new TrailerError(failure);
        long kept = choice.Subtitles.Sum(i => bytes[i]) + (choice.AudioMode == "copy"
            ? choice.Audio.Sum(i => bytes[i]) : (long)Math.Ceiling(media.Seconds * 20000 * choice.Audio.Length));
        // Stream copy preserves payloads, the new muxer's headers may differ.
        long overhead = Math.Clamp(size - bytes.Values.Sum(), 0, size / 20);
        return SavingsPlan.Create(preset, choice, media, size, bytes[videoIds[0]], kept, overhead);
    }

    internal static void Adaptive(List<string> args, TrailerProfile p, int rate, bool reducedLoad = false)
    {
        if (rate < 16000) throw new TrailerSkipped("После выбора звука и субтитров для видео остаётся слишком мало места.");
        string average = rate.ToString(CultureInfo.InvariantCulture);
        string peak = (rate * 2L).ToString(CultureInfo.InvariantCulture);
        args.AddRange(["-b:v", average]);
        switch (p.Device)
        {
            case "cpu":
                args.AddRange(["-preset", p.Codec == "av1" ? "6" : "slow"]);
                if (p.Codec == "hevc") args.AddRange(["-x265-params", $"pools={Threads(reducedLoad)}:frame-threads=1:log-level=error"]);
                if (p.Codec == "av1") { args.AddRange(["-svtav1-params", "lp=" + Threads(reducedLoad)]); return; }
                break;
            case "nv0" or "nv1":
                args.AddRange(["-gpu", p.Device[2..], "-preset", "p7", "-tune", "hq", "-rc", "vbr",
                    "-multipass", "fullres", "-rc-lookahead", "24", "-spatial-aq", "1", "-temporal-aq", "1", "-aq-strength", "8"]);
                break;
            case "qsv": args.AddRange(["-preset", "slow"]); break;
            case "amf": args.AddRange(["-quality", "quality", "-rc", "vbr_peak"]); break;
            case "vt": args.AddRange(["-allow_sw", "0"]); return;
            default: args.AddRange(["-rc_mode", "VBR"]); break;
        }
        args.AddRange(["-maxrate", peak, "-bufsize", peak]);
    }

    internal static async Task<MetricSupport> FiltersAsync(string exe, CancellationToken token)
    {
        bool ssim = false, vmaf = false;
        await RunAsync(exe, ["-hide_banner", "-filters"], 20, null, token,
            "Не удалось получить фильтры FFmpeg.", line =>
            {
                var parts = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                if (parts.Length < 2) return;
                if (parts[1] == "libvmaf") vmaf = true;
                if (parts[1] == "ssim") ssim = true;
            }).ConfigureAwait(false);
        return new(ssim, vmaf);
    }

    internal static double VmafScore(Stream stream, int expected)
    {
        const string error = "Не удалось проверить все кадры по VMAF.";
        if (expected <= 0 || stream.Length is <= 0 or > 96 * 1024 * 1024) throw new TrailerError(error);
        using var root = JsonDocument.Parse(stream);
        if (!root.RootElement.TryGetProperty("frames", out var frames) || frames.GetArrayLength() != expected)
            throw new TrailerError(error);
        double total = 0;
        int n = 0;
        foreach (var frame in frames.EnumerateArray())
        {
            if (frame.GetProperty("frameNum").GetInt32() != n++ ||
                !frame.GetProperty("metrics").TryGetProperty("vmaf", out var metric) ||
                !metric.TryGetDouble(out var score) || !double.IsFinite(score) || score is < 0 or > 100)
                throw new TrailerError(error);
            total += score;
        }
        return total / expected;
    }
}
