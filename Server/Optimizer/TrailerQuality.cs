using System.Globalization;

namespace Mediaflow.Optimizer;

// These are conservative acceptance criteria for this profile, not a perceptual guarantee.
// Failing the check never grants permission to replace a file.
internal sealed record QualityScore(int Frames, double Mean, double P05, double Minimum, int Attempt)
{
    internal bool Passed => Frames > 0 && Mean >= .985 && P05 >= .970 && Minimum >= .90;
}

internal static partial class TrailerEncoding
{
    internal static void Visual(List<string> args, TrailerProfile p, int shortSide, int attempt)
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
                if (p.Codec == "hevc") args.AddRange(["-x265-params", "pools=2:frame-threads=1:log-level=error"]);
                if (p.Codec == "av1") args.AddRange(["-svtav1-params", "lp=2"]);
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
        int frames, int attempt, Action<int> progress, CancellationToken token)
    {
        const string failure = "Не удалось сравнить все кадры. Проверьте поддержку фильтра SSIM в FFmpeg.";
        // Reserve stdout for the filter's per-frame records.
        var args = Base(null, progress: false);
        Input(args, original, format);
        args.AddRange(["-threads", "2"]);
        Input(args, part, format);
        // Sequence numbers avoid rounding differences between MKV and MP4 timestamps.
        // No scaling, frame interpolation or repeating the last frame to pad a short output.
        args.AddRange(["-filter_complex_threads", "1", "-filter_complex",
            "[0:v:0]settb=1/25,setpts=N[ref];[1:v:0]settb=1/25,setpts=N[out];" +
            "[out][ref]ssim=stats_file=-:shortest=1:repeatlast=0[scored]",
            "-map", "[scored]", "-an", "-sn", "-fps_mode", "passthrough", "-f", "null", "-"]);
        var values = new List<double>(Math.Min(frames, 65536));
        await RunAsync(exe, args, 1800, null, token, failure, line =>
        {
            if (!line.StartsWith("n:", StringComparison.Ordinal)) return;
            int pos = line.IndexOf("All:", StringComparison.Ordinal);
            if (pos < 0 || values.Count >= frames) throw new TrailerError(failure);
            var field = line.AsSpan(pos + 4).TrimStart();
            int end = field.IndexOf(' ');
            if (!double.TryParse(end < 0 ? field : field[..end], NumberStyles.Float, CultureInfo.InvariantCulture, out var score)
                || !double.IsFinite(score) || score is < -1 or > 1.001) throw new TrailerError(failure);
            values.Add(score);
            if (values.Count % 20 == 0) progress(100 * values.Count / frames);
        }).ConfigureAwait(false);
        if (values.Count != frames || frames <= 0) throw new TrailerError(failure);
        values.Sort();
        return new(frames, values.Average(), values[(frames - 1) / 20], values[0], attempt);
    }
}
