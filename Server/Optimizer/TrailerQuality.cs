using System.Globalization;

namespace Mediaflow.Optimizer;

// These are conservative acceptance criteria for this profile, not a perceptual guarantee.
// Failing the check never grants permission to replace a file.
internal sealed record MetricSupport(bool Ssim, bool Vmaf)
{
    internal MetricSupport Select(string? mode)
    {
        if (mode == "none") return new(false, false);
        bool ssim = mode != "vmaf";
        bool vmaf = mode is "vmaf" or "both" || (mode == null && Vmaf);
        if (ssim && !Ssim) throw new TrailerResourceError("В FFmpeg нет SSIM. Измените выбор проверки качества.");
        if (vmaf && !Vmaf) throw new TrailerResourceError("В FFmpeg нет фильтра libvmaf. Отключите VMAF или выберите другой FFmpeg.");
        return new(ssim, vmaf);
    }
}

internal sealed record QualityScore(int Frames, double? Mean, double? P05, double? Minimum, int Attempt, double? Vmaf = null)
{
    internal bool Passed => Frames > 0 && Mean >= .985 && P05 >= .970 && Minimum >= .90;
}

internal static partial class TrailerEncoding
{
    internal static void Visual(List<string> args, TrailerProfile p, int shortSide, int attempt, bool reducedLoad = false)
    {
        // Start near the per-resolution CQ settings used in the trailer workflow.
        // Spend extra bits only on a second pass after the comparison has failed.
        int boost = attempt == 2 ? 3 : 0;
        int tier = shortSide <= 576 ? 18 : shortSide <= 720 ? 19 : shortSide <= 1080 ? 20 : 23;
        int cq = tier - boost;
        switch (p.Device)
        {
            case "cpu":
                int crf = (p.Codec == "av1" ? 26 : p.Codec == "hevc" ? 19 : 18) - boost;
                args.AddRange(["-crf", N(crf), "-preset", p.Codec == "av1" ? "6" : "slow"]);
                if (p.Codec == "hevc") args.AddRange(["-x265-params", $"pools={Threads(reducedLoad)}:frame-threads=1:log-level=error"]);
                if (p.Codec == "av1") args.AddRange(["-svtav1-params", "lp=" + Threads(reducedLoad)]);
                break;
            case "nv0" or "nv1":
                args.AddRange(["-gpu", p.Device[2..], "-preset", "p7", "-tune", "hq", "-rc", "vbr",
                    "-cq", N(cq), "-b:v", "0", "-spatial-aq", "1", "-temporal-aq", "1", "-aq-strength", "8"]);
                break;
            case "qsv":
                args.AddRange(["-global_quality", N(cq), "-preset", "slow"]);
                break;
            case "amf":
                args.AddRange(["-quality", "quality", "-rc", "cqp", "-qp_i", N(cq), "-qp_p", N(cq)]);
                break;
            case "vt":
                args.AddRange(["-allow_sw", "0", "-q:v", attempt == 1 ? "70" : "82"]);
                break;
            default:
                args.AddRange(["-rc_mode", "CQP", "-qp", N(cq)]);
                break;
        }
        static string N(int n) => n.ToString(CultureInfo.InvariantCulture);
    }

    internal static async Task<QualityScore> CompareAsync(string exe, string original, string part, string format,
        int frames, int attempt, Action<int> progress, CancellationToken token, bool vmaf = false, bool reducedLoad = false, bool ssim = true)
    {
        if (!ssim && !vmaf) throw new ArgumentException("Select at least one metric.");
        if (!vmaf) return await CompareCore(null).ConfigureAwait(false);
        var directory = Directory.CreateTempSubdirectory("mfo-metrics-");
        try { return await CompareCore(directory.FullName).ConfigureAwait(false); }
        finally
        {
            File.Delete(Path.Combine(directory.FullName, "scores.json"));
            directory.Delete();
        }

        async Task<QualityScore> CompareCore(string? outputDirectory)
        {
            return await MeasureAsync(exe, original, part, format, frames, attempt, progress, token, outputDirectory, reducedLoad, ssim).ConfigureAwait(false);
        }
    }

    private static async Task<QualityScore> MeasureAsync(string exe, string original, string part, string format,
        int frames, int attempt, Action<int> progress, CancellationToken token, string? outputDirectory, bool reducedLoad, bool ssim)
    {
        string failure = outputDirectory == null
            ? "Не удалось сравнить все кадры. Проверьте поддержку фильтра SSIM в FFmpeg."
            : "Не удалось измерить VMAF. Проверьте фильтр libvmaf, модель и доступ к временной папке.";
        // Reserve stdout for the filter's per-frame records.
        var args = Base(null, progress: !ssim, reducedLoad: reducedLoad);
        if (reducedLoad) args.AddRange(["-readrate", "2"]);
        Input(args, original, format);
        args.AddRange(["-threads", Threads(reducedLoad)]);
        Input(args, part, format);
        // Sequence numbers avoid rounding differences between MKV and MP4 timestamps.
        // No scaling, frame interpolation or repeating the last frame to pad a short output.
        string vmafFilter = $"libvmaf=n_threads={Threads(reducedLoad)}:log_fmt=json:log_path=scores.json:shortest=1:repeatlast=0[scored]";
        args.AddRange(["-filter_complex_threads", "1", "-filter_complex",
            "[0:v:0]settb=1/25,setpts=N[ref];[1:v:0]settb=1/25,setpts=N[out];" +
            (outputDirectory == null
                ? "[out][ref]ssim=stats_file=-:shortest=1:repeatlast=0[scored]"
                : !ssim ? "[out][ref]" + vmafFilter
                : "[ref]split=2[a][b];[out][a]ssim=stats_file=-:shortest=1:repeatlast=0[paired];[paired][b]" + vmafFilter),
            "-map", "[scored]", "-an", "-sn", "-fps_mode", "passthrough", "-f", "null", "-"]);
        var values = new List<double>(Math.Min(frames, 65536));
        await RunAsync(exe, args, 1800, null, token, failure, line =>
        {
            if (!ssim)
            {
                if (line.StartsWith("frame=", StringComparison.Ordinal) && int.TryParse(line.AsSpan(6), out int n) && frames > 0)
                    progress(Math.Clamp((int)(100L * n / frames), 0, 99));
                return;
            }
            if (!line.StartsWith("n:", StringComparison.Ordinal)) return;
            int pos = line.IndexOf("All:", StringComparison.Ordinal);
            if (pos < 0 || values.Count >= frames) throw new TrailerError(failure);
            var field = line.AsSpan(pos + 4).TrimStart();
            int end = field.IndexOf(' ');
            if (!double.TryParse(end < 0 ? field : field[..end], NumberStyles.Float, CultureInfo.InvariantCulture, out var score)
                || !double.IsFinite(score) || score is < -1 or > 1.001) throw new TrailerError(failure);
            values.Add(score);
            if (values.Count % 20 == 0) progress(100 * values.Count / frames);
        }, outputDirectory).ConfigureAwait(false);
        if ((ssim && values.Count != frames) || frames <= 0) throw new TrailerError(failure);
        values.Sort();
        double? vmaf = null;
        if (outputDirectory != null)
        {
            try
            {
                using var results = File.OpenRead(Path.Combine(outputDirectory, "scores.json"));
                vmaf = VmafScore(results, frames);
            }
            catch (Exception ex) when (ex is IOException or System.Text.Json.JsonException or InvalidOperationException or KeyNotFoundException)
            { throw new TrailerError("Не удалось прочитать результаты VMAF."); }
        }
        if (!ssim) return new(frames, null, null, null, attempt, vmaf);
        return new(frames, values.Average(), values[(frames - 1) / 20], values[0], attempt, vmaf);
    }
}
