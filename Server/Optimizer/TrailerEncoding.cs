using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

namespace Mediaflow.Optimizer;

internal sealed record TrailerTrack(int Index, TrackInfo Info, string? Title, string? Language, string Disposition, int Packets);
internal sealed record TrailerMedia(string Codec, int Width, int Height, double Seconds, int Frames,
    TrailerTrack[] Audio, TrailerTrack[] Subtitles);
internal sealed record EncoderDevice(string Id, string Name, string[] Codecs);

public static partial class Analyzer
{
    internal static TrailerMedia TrailerStreams(JsonDocument? probe, string? range)
    {
        if (probe == null) throw new TrailerError("Не удалось прочитать все потоки через ffprobe.");
        var root = probe.RootElement;
        var streams = Children(root, "streams");
        var videos = streams.Where(s => Text(s, "codec_type") == "video").ToArray();
        if (videos.Length != 1 || streams.Any(s => Text(s, "codec_type") is not ("audio" or "video" or "subtitle"))
            || Flag(videos[0], "attached_pic"))
            throw new TrailerError("Нужен один видеопоток без обложек, вложений и служебных дорожек.");
        var video = videos[0];
        if (Hdr(video, range) != null || Text(video, "pix_fmt") is not ("yuv420p" or "yuvj420p" or "nv12")
            || Children(video, "side_data_list").Any(s => Field(s, "rotation").ToString() is not ("" or "0")))
            throw new TrailerError("Поддерживаются только обычные 8-битные SDR-трейлеры без поворота. HDR и Dolby Vision защищены.");
        if (Number(Field(root, "format"), "duration") is not (> 0 and <= 600) ||
            Dimension(video, "width") is not (>= 16 and <= 4096) || Dimension(video, "height") is not (>= 16 and <= 4096)
            || Code(Text(video, "codec_name")) is not { } codec)
            throw new TrailerError("Допустим ролик до 10 минут и до 4096 пикселей по каждой стороне.");
        int Packets(JsonElement stream) => Number(stream, "nb_read_packets") is > 0 and <= 2000000
            ? (int)Number(stream, "nb_read_packets")!.Value : throw new TrailerError("Есть пустые или повреждённые потоки.");
        TrailerTrack[] Select(string type) => streams.Where(s => Text(s, "codec_type") == type).Select(s =>
        {
            var tags = Field(s, "tags");
            string[] flags = ["default", "forced", "original", "comment", "visual_impaired", "hearing_impaired", "dub"];
            var disposition = string.Join("+", flags.Where(f => Flag(s, f)));
            var title = Text(tags, "title");
            return new TrailerTrack(Field(s, "index").GetInt32(), Track(s), title?[..Math.Min(120, title.Length)],
                Text(tags, "language"), disposition == "" ? "0" : disposition, Packets(s));
        }).ToArray();
        return new(codec, Dimension(video, "width")!.Value, Dimension(video, "height")!.Value,
            Number(Field(root, "format"), "duration")!.Value, Packets(video), Select("audio"), Select("subtitle"));
    }
}

internal static partial class TrailerEncoding
{
    private static readonly string[] Codecs = ["h264", "hevc", "av1"];
    internal static List<EncoderDevice> Devices()
    {
        var devices = new List<EncoderDevice> { new("cpu", "Процессор · CPU", Codecs) };
        if (OperatingSystem.IsMacOS())
            devices.Add(new("vt", "Apple · VideoToolbox", ["h264", "hevc"]));
        if (OperatingSystem.IsWindows() || OperatingSystem.IsLinux())
        {
            // GPU numbers refer to the devices visible to FFmpeg, including inside Docker.
            devices.Add(new("nv0", "NVIDIA · NVENC 0", Codecs));
            devices.Add(new("nv1", "NVIDIA · NVENC 1", Codecs));
            devices.Add(new("qsv", "Intel · Quick Sync", Codecs));
        }
        if (OperatingSystem.IsWindows()) devices.Add(new("amf", "AMD · AMF", Codecs));
        if (OperatingSystem.IsLinux())
            for (int i = 128; i < 144; i++)
                if (File.Exists("/dev/dri/renderD" + i))
                    devices.Add(new("va" + i, "VA-API · renderD" + i, Codecs));
        return devices;
    }

    internal static void Validate(TrailerProfile? profile)
    {
        if (profile == null || profile.Metrics is not (null or "ssim" or "vmaf" or "both" or "none") ||
            (profile.Metrics != null && SmartPreset.Find(profile) == null) ||
            (SmartPreset.Find(profile) == null && profile.Quality is not ("compact" or "balanced" or "quality" or "visual")) ||
            !Devices().Any(d => d.Id == profile.Device && d.Codecs.Contains(profile.Codec)))
            throw new TrailerError("Выберите доступное устройство, кодек и качество.");
    }

    internal static void Validate(TrailerChoice choice, TrailerMedia media)
    {
        Validate(choice.Profile);
        if (choice.CopyVideo && choice.Profile.Codec != media.Codec)
            throw new TrailerError("Для копирования нужен исходный кодек видео.");
        if (!choice.CopyVideo && (choice.Profile.Quality == "visual" || SmartPreset.Find(choice.Profile) != null) && (media.Width % 2 != 0 || media.Height % 2 != 0))
            throw new TrailerError("Для сохранения разрешения нужны чётные размеры кадра.");
        static bool Valid(int[]? indexes, TrailerTrack[] tracks) => indexes != null &&
            indexes.All(i => tracks.Any(t => t.Index == i)) && indexes.SequenceEqual(indexes.Distinct().Order());
        if (!Valid(choice.Audio, media.Audio) || !Valid(choice.Subtitles, media.Subtitles) ||
            (media.Audio.Length > 0 && choice.Audio.Length == 0) || choice.AudioMode is not ("copy" or "aac"))
            throw new TrailerError("Проверьте выбор дорожек. Если у ролика есть звук, оставьте хотя бы одну аудиодорожку.");
    }

    internal static (int Width, int Height) Dimensions(TrailerMedia m, TrailerChoice? choice = null)
    {
        if (choice?.CopyVideo == true || choice?.Profile.Quality == "visual" || (choice != null && SmartPreset.Find(choice.Profile) != null)) return (m.Width, m.Height);
        var scale = Math.Min(1, Math.Min(1920d / m.Width, 1080d / m.Height));
        return (Math.Max(2, (int)(m.Width * scale) & ~1), Math.Max(2, (int)(m.Height * scale) & ~1));
    }

    // The MP4 muxer promotes the first remaining track if the previous default
    // was deselected. Show that change before encoding and verify it explicitly.
    internal static TrailerMedia OutputFlags(TrailerMedia media, TrailerChoice choice, string format)
    {
        if (format != "mov") return media;
        static TrailerTrack[] Defaults(TrailerTrack[] streams, int[] ids)
        {
            if (ids.Length == 0 || streams.Any(s => ids.Contains(s.Index) && s.Disposition.Split('+').Contains("default")))
                return streams;
            return streams.Select(s => s.Index != ids[0] ? s : s with
                { Disposition = s.Disposition == "0" ? "default" : "default+" + s.Disposition }).ToArray();
        }
        return media with { Audio = Defaults(media.Audio, choice.Audio), Subtitles = Defaults(media.Subtitles, choice.Subtitles) };
    }

    internal static string Encoder(TrailerProfile p) => p.Device switch
    {
        "cpu" => p.Codec == "h264" ? "libx264" : p.Codec == "hevc" ? "libx265" : "libsvtav1",
        "vt" => p.Codec + "_videotoolbox",
        "nv0" or "nv1" => p.Codec + "_nvenc",
        "amf" => p.Codec + "_amf",
        "qsv" => p.Codec + "_qsv",
        _ => p.Codec + "_vaapi"
    };

    private static string Threads(bool reducedLoad) => reducedLoad ? "1" : "2";

    private static void Video(List<string> args, TrailerProfile p, int width, int height, int attempt = 1, int rate = 0,
        bool reducedLoad = false)
    {
        var va = p.Device.StartsWith("va", StringComparison.Ordinal);
        var filter = $"scale={width}:{height}:flags=lanczos," + (va ? "format=nv12,hwupload" :
            p.Device == "qsv" ? "format=nv12" : "format=yuv420p");
        args.AddRange(["-vf", filter, "-c:v", Encoder(p), "-threads:v", Threads(reducedLoad)]);
        if (SmartPreset.Find(p) != null && rate != 0)
        {
            Adaptive(args, p, rate, reducedLoad);
            return;
        }
        if (p.Quality == "visual" || SmartPreset.Find(p) != null)
        {
            Visual(args, p, Math.Min(width, height), attempt, reducedLoad);
            return;
        }
        var tier = p.Quality switch { "compact" => 0, "balanced" => 1, _ => 2 };
        var bitrate = new[] { "2000k", "4000k", "6000k" }[tier];
        if (p.Device == "cpu")
        {
            int crf = (p.Codec == "av1" ? 37 : p.Codec == "hevc" ? 29 : 26) - 4 * tier;
            args.AddRange(["-crf", crf.ToString(CultureInfo.InvariantCulture), "-preset", p.Codec == "av1" ? "8" : "fast"]);
            if (p.Codec == "av1") args.AddRange(["-svtav1-params", "lp=" + Threads(reducedLoad)]);
            else
            {
                if (p.Codec == "hevc") args.AddRange(["-x265-params", $"pools={Threads(reducedLoad)}:frame-threads=1:log-level=error"]);
                args.AddRange(["-maxrate", bitrate, "-bufsize", "12000k"]);
            }
        }
        else
        {
            args.AddRange(["-b:v", bitrate]);
            if (p.Device is "nv0" or "nv1") args.AddRange(["-gpu", p.Device[2..]]);
            if (p.Device == "vt") args.AddRange(["-allow_sw", "0"]);
        }
    }

    private static List<string> Base(TrailerProfile? profile, bool progress = true, bool reducedLoad = false)
    {
        var args = new List<string> { "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-n",
            "-filter_threads", "1", "-threads", Threads(reducedLoad), "-nostats" };
        if (progress) args.AddRange(["-progress", "pipe:1"]);
        if (profile?.Device.StartsWith("va", StringComparison.Ordinal) == true)
            args.AddRange(["-vaapi_device", "/dev/dri/renderD" + profile.Device[2..]]);
        return args;
    }

    internal static Task TestAsync(string exe, TrailerProfile profile, CancellationToken token, bool reducedLoad = false)
    {
        Validate(profile);
        var args = Base(profile, reducedLoad: reducedLoad);
        args.AddRange(["-f", "lavfi", "-i", "color=size=640x360:rate=25", "-frames:v", "3"]);
        Video(args, profile, 640, 360, rate: 800000, reducedLoad: reducedLoad);
        args.AddRange(["-f", "null", "-"]);
        return RunAsync(exe, args, 30, null, token,
            "FFmpeg не смог запустить " + Encoder(profile) + ". Проверьте драйвер, доступ службы к устройству и поддержку кодека.");
    }

    private static void Input(List<string> args, string path, string format) =>
        args.AddRange(["-protocol_whitelist", "file", "-max_streams", "128", "-f", format, "-i", path]);

    internal static Task EncodeAsync(string exe, string path, string output, string format, TrailerMedia media,
        TrailerChoice choice, long maxBytes, Action<double> progress, CancellationToken token, int attempt = 1, int rate = 0,
        bool reducedLoad = false)
    {
        var args = Base(choice.CopyVideo ? null : choice.Profile, reducedLoad: reducedLoad);
        // Pace input on hardware encoders too. Limit only the worker, never Jellyfin playback.
        if (reducedLoad) args.AddRange(["-readrate", "1"]);
        Input(args, path, format);
        args.AddRange(["-map", "0:v:0"]);
        void Map(int[] ids, TrailerTrack[] tracks, string type)
        {
            for (int i = 0; i < ids.Length; i++)
            {
                var track = tracks.Single(t => t.Index == ids[i]);
                args.AddRange(["-map", "0:" + track.Index, $"-disposition:{type}:{i}", track.Disposition]);
            }
        }
        Map(choice.Audio, media.Audio, "a");
        Map(choice.Subtitles, media.Subtitles, "s");
        var (w, h) = Dimensions(media, choice);
        if (choice.CopyVideo) args.AddRange(["-c:v", "copy"]);
        else Video(args, choice.Profile, w, h, attempt, rate, reducedLoad);
        args.AddRange(["-fps_mode", "passthrough", "-map_chapters", "0", "-c:s", "copy", "-c:a", choice.AudioMode]);
        if (choice.AudioMode == "aac" && choice.Audio.Length > 0)
            args.AddRange(["-ac", "2", "-b:a", "160k", "-threads:a", "1"]);
        if (format == "mov")
        {
            if (choice.Profile.Codec == "hevc") args.AddRange(["-tag:v", "hvc1"]);
            args.AddRange(["-movflags", "+faststart", "-f", "mp4"]);
        }
        else args.AddRange(["-default_mode", "passthrough", "-f", "matroska"]);
        args.AddRange(["-fs", maxBytes.ToString(CultureInfo.InvariantCulture), output]);
        return RunAsync(exe, args, 3600, progress, token,
            "Ошибка FFmpeg. Проверьте доступ на запись, совместимость дорожек с контейнером и выбранное устройство.");
    }

    internal static Task DecodeAsync(string exe, string path, string format, CancellationToken token, bool reducedLoad = false)
    {
        var args = Base(null, reducedLoad: reducedLoad);
        if (reducedLoad) args.AddRange(["-readrate", "2"]);
        Input(args, path, format);
        args.AddRange(["-map", "0:v:0", "-map", "0:a?", "-f", "null", "-"]);
        return RunAsync(exe, args, 900, null, token, "Проверка декодирования видео и звука завершилась ошибкой.");
    }

    internal static void Verify(TrailerMedia source, TrailerMedia result, TrailerChoice choice)
    {
        var dimensions = Dimensions(source, choice);
        if (result.Codec != choice.Profile.Codec || dimensions != (result.Width, result.Height) ||
            Math.Abs(result.Seconds - source.Seconds) > Math.Clamp(source.Seconds * .005, .25, 1)
            || result.Frames != source.Frames)
            throw new TrailerError("Не совпадают кодек, размер кадра, количество кадров или длительность результата.");
        bool Match(TrailerTrack[] before, TrailerTrack[] after, int[] ids, bool aac)
        {
            if (ids.Length != after.Length) return false;
            for (int i = 0; i < ids.Length; i++)
            {
                var a = before.Single(t => t.Index == ids[i]);
                var b = after[i];
                if (a.Language != b.Language || a.Disposition != b.Disposition ||
                    (aac ? b.Info.Codec != "aac" || b.Info.Channels != 2 :
                        a.Info.Codec != b.Info.Codec || a.Info.Channels != b.Info.Channels || a.Packets != b.Packets))
                    return false;
            }
            return true;
        }
        if (!Match(source.Audio, result.Audio, choice.Audio, choice.AudioMode == "aac") ||
            !Match(source.Subtitles, result.Subtitles, choice.Subtitles, false))
            throw new TrailerError("Состав, языки или флаги дорожек изменились. Проверьте выбор и совместимость с контейнером.");
    }

    private static async Task RunAsync(string exe, List<string> args, int seconds, Action<double>? progress,
        CancellationToken token, string failure, Action<string>? lineHandler = null, string? workDirectory = null)
    {
        token.ThrowIfCancellationRequested();
        var start = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true };
        if (workDirectory != null) start.WorkingDirectory = workDirectory;
        start.Environment.Remove("FFREPORT");
        foreach (var arg in args) start.ArgumentList.Add(arg);
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(token);
        limit.CancelAfter(TimeSpan.FromSeconds(seconds));
        using var proc = Process.Start(start) ?? throw new TrailerError(failure);
        void Stop()
        {
            try { if (!proc.HasExited) proc.Kill(true); }
            catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception or NotSupportedException) { }
        }
        try
        {
            using var registration = limit.Token.Register(Stop);
            if (OperatingSystem.IsLinux() || OperatingSystem.IsWindows())
                try { proc.PriorityClass = ProcessPriorityClass.BelowNormal; }
                catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception or NotSupportedException) { }
            var drain = proc.StandardError.BaseStream.CopyToAsync(Stream.Null);
            while (await proc.StandardOutput.ReadLineAsync().ConfigureAwait(false) is { } line)
            {
                lineHandler?.Invoke(line);
                if (line.StartsWith("out_time_us=", StringComparison.Ordinal) &&
                    long.TryParse(line.AsSpan(12), CultureInfo.InvariantCulture, out long us)) progress?.Invoke(us / 1e6);
            }
            await Task.WhenAll(drain, proc.WaitForExitAsync()).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if (limit.IsCancellationRequested) throw new TrailerError("FFmpeg превысил отведённое время.");
            if (proc.ExitCode != 0) throw new TrailerError(failure);
        }
        finally { Stop(); }
    }
}
