using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using MediaBrowser.Common.Configuration;
using MediaBrowser.Controller.Configuration;
using MediaBrowser.Controller.MediaEncoding;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Statistics;

internal sealed record LiveStreamSample(string Container, OutputTrack? Video, OutputTrack? Audio);
internal sealed record OutputTrack(string? Codec, int? Width, int? Height, double? FramesPerSecond,
    string? Range, string? Profile, string? ColorSpace, int? BitDepth, int? Channels, int? SampleRate, int? Bitrate);

// A job's Framerate is encoder throughput. Inspect a bounded sample of its actual output
// instead. Only the admin detail view opts in, never the collector or the live sessions list.
public sealed class LiveStreamProbe(ITranscodeManager jobs, IMediaEncoder encoder,
    IServerConfigurationManager configuration, IMemoryCache cache, ILogger<LiveStreamProbe> logger)
{
    private readonly SemaphoreSlim _slot = new(1, 1);

    internal async Task<LiveStreamSample?> Read(string play, string device, string source, CancellationToken ct)
    {
        if (string.IsNullOrEmpty(play) || string.IsNullOrEmpty(device) || string.IsNullOrEmpty(source)) return null;
        try
        {
            var job = jobs.GetTranscodingJob(play);
            if (job?.Path == null || job.PlaySessionId != play || job.DeviceId != device ||
                !string.Equals(job.MediaSource?.Id, source, StringComparison.OrdinalIgnoreCase)) return null;
            var key = (typeof(LiveStreamProbe), job.Id, play, device, source);
            if (cache.TryGetValue(key, out LiveStreamSample? known)) return known;
            if (!_slot.Wait(0)) return null;
            try
            {
                cache.Set<LiveStreamSample?>(key, null, new MemoryCacheEntryOptions().SetSize(1)
                    .SetAbsoluteExpiration(TimeSpan.FromSeconds(5)));
                using var limit = CancellationTokenSource.CreateLinkedTokenSource(ct);
                limit.CancelAfter(TimeSpan.FromSeconds(2));
                var sample = await Probe(job.Path, limit.Token).ConfigureAwait(false);
                if (sample == null || jobs.GetTranscodingJob(play)?.Id != job.Id) return null;
                return cache.Set(key, sample, new MemoryCacheEntryOptions().SetSize(1)
                    .SetAbsoluteExpiration(TimeSpan.FromMinutes(2)));
            }
            finally { _slot.Release(); }
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            logger.LogDebug("Live stream sample unavailable ({Type})", ex.GetType().Name);
            return null;
        }
    }

    private async Task<LiveStreamSample?> Probe(string playlist, CancellationToken ct)
    {
        if (!Path.IsPathFullyQualified(playlist) || Path.GetExtension(playlist) != ".m3u8") return null;
        var folder = Path.GetDirectoryName(playlist)!;
        var prefix = Path.GetFileNameWithoutExtension(playlist);
        if (!Path.TrimEndingDirectorySeparator(Path.GetFullPath(configuration.GetTranscodePath())).Equals(
                Path.GetFullPath(folder), OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)
            || prefix.Length == 0 || !prefix.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_')) return null;
        // Never follow playlist entries, URLs or player-supplied paths. A following segment
        // proves this one is closed. Fragmented MP4 also needs the matching init segment.
        foreach (var path in Directory.EnumerateFiles(folder, prefix + "*"))
        {
            ct.ThrowIfCancellationRequested();
            var extension = Path.GetExtension(path);
            if (extension is not (".ts" or ".mp4" or ".m4s")) continue;
            var name = Path.GetFileNameWithoutExtension(path);
            if (name.Length <= prefix.Length || !int.TryParse(name.AsSpan(prefix.Length), NumberStyles.None,
                CultureInfo.InvariantCulture, out var index) || index == int.MaxValue) continue;
            if (!File.Exists(Path.Combine(folder, prefix + (index + 1).ToString(CultureInfo.InvariantCulture) + extension))) continue;
            var ts = extension == ".ts";
            var files = ts ? new[] { path } : [Path.Combine(folder, prefix + "-1" + extension), path];
            if (files.Any(f => !File.Exists(f) || (File.GetAttributes(f) & FileAttributes.ReparsePoint) != 0)) continue;
            return await Inspect(files, ts, ct).ConfigureAwait(false);
        }
        return null;
    }

    private async Task<LiveStreamSample?> Inspect(string[] files, bool ts, CancellationToken ct)
    {
        // Only a pipe, with a fixed demuxer. No filesystem/network protocols or path in argv.
        var start = new ProcessStartInfo(encoder.ProbePath)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            ArgumentList = { "-v", "quiet", "-protocol_whitelist", "pipe", "-f", ts ? "mpegts" : "mov",
                "-probesize", "2097152", "-analyzeduration", "1500000", "-read_intervals", "%+#320",
                "-show_entries", "stream=index,codec_type,codec_name,width,height,profile,pix_fmt,color_transfer,color_space,bits_per_raw_sample,avg_frame_rate,r_frame_rate,channels,sample_rate:packet=stream_index,size,duration_time",
                "-of", "json", "-i", "pipe:0" }
        };
        using var process = Process.Start(start);
        if (process == null) return null;
        using var timeout = ct.Register(() => { try { process.Kill(); } catch (InvalidOperationException) { } });
        var result = process.StandardOutput.ReadToEndAsync(ct);
        var errors = process.StandardError.ReadToEndAsync(ct);
        try
        {
            using var input = process.StandardInput.BaseStream;
            var buffer = new byte[65536];
            var left = 4 * 1024 * 1024;
            foreach (var file in files)
            {
                using var segment = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
                while (left > 0)
                {
                    var n = await segment.ReadAsync(buffer.AsMemory(0, Math.Min(left, buffer.Length)), ct).ConfigureAwait(false);
                    if (n == 0) break;
                    left -= n;
                    await input.WriteAsync(buffer.AsMemory(0, n), ct).ConfigureAwait(false);
                }
            }
        }
        catch (IOException) { /* ffprobe may exit after its packet budget. */ }
        await process.WaitForExitAsync(ct).ConfigureAwait(false);
        await errors.ConfigureAwait(false);
        var json = await result.ConfigureAwait(false);
        if (process.ExitCode != 0) return null;
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        if (!root.TryGetProperty("streams", out var streams)) return null;
        OutputTrack? Track(string type)
        {
            var matches = streams.EnumerateArray().Where(s => Field(s, "codec_type") == type).ToArray();
            if (matches.Length != 1) return null;
            var s = matches[0];
            var depth = Number(s, "bits_per_raw_sample") ?? Field(s, "pix_fmt") switch
            {
                "yuv420p" or "yuv422p" or "yuv444p" or "nv12" => 8,
                "yuv420p10le" or "yuv422p10le" or "yuv444p10le" or "p010le" => 10,
                _ => (int?)null
            };
            var range = Field(s, "color_transfer") switch
            {
                "smpte2084" => "HDR (PQ)", "arib-std-b67" => "HLG",
                "bt709" or "smpte170m" or "bt470bg" => "SDR", _ => null
            };
            return new(Field(s, "codec_name"), Number(s, "width"), Number(s, "height"),
                Rate(Field(s, "avg_frame_rate")) ?? Rate(Field(s, "r_frame_rate")), range, Field(s, "profile"),
                Field(s, "color_space"), depth, Number(s, "channels"), Number(s, "sample_rate"),
                PacketRate(root, Field(s, "index")));
        }
        return new(ts ? "ts" : "mp4", Track("video"), Track("audio"));
    }

    private static string? Field(JsonElement s, string key) => s.TryGetProperty(key, out var v) ? v.ToString() : null;
    private static int? Number(JsonElement s, string key) => int.TryParse(Field(s, key), out var n) && n > 0 ? n : null;
    private static double? Rate(string? text) => text?.Split('/') is [var a, var b] &&
        int.TryParse(a, out var n) && int.TryParse(b, out var d) && n > 0 && d > 0 ? (double)n / d : null;

    private static int? PacketRate(JsonElement root, string? index)
    {
        if (index == null || !root.TryGetProperty("packets", out var packets)) return null;
        double bytes = 0, seconds = 0;
        foreach (var packet in packets.EnumerateArray())
        {
            if (Field(packet, "stream_index") != index || Number(packet, "size") is not int size ||
                !double.TryParse(Field(packet, "duration_time"), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) || d <= 0) continue;
            bytes += size;
            seconds += d;
        }
        var bps = bytes * 8 / seconds;
        return seconds >= 0.5 && bps is > 0 and < int.MaxValue ? (int)Math.Round(bps) : null;
    }
}
