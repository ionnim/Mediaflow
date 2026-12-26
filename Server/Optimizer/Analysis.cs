using System.Globalization;
using System.Text.Json;

namespace Mediaflow.Optimizer;

public static partial class Analyzer
{
    private const long MiB = 1024L * 1024;
    private const long GiB = 1024 * MiB;

    public static async Task<AnalysisResult> InspectAsync(Asset asset, string? probePath, string[] keepLanguages,
        CancellationToken token, bool reducedLoad = false, string? dubLanguage = null)
    {
        token.ThrowIfCancellationRequested();
        using var probe = asset.Kind == "disc" ? null :
            await AnalysisProbe.ReadAsync(probePath, asset.Path, token, reducedLoad).ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        return Evaluate(asset, keepLanguages, probe, dubLanguage);
    }

    internal static AnalysisResult Evaluate(Asset asset, string[] keepLanguages, JsonDocument? probe, string? dubLanguage = null)
    {
        var findings = new List<Advice>();
        var container = Code(asset.Container);
        var codec = Code(asset.VideoCodec);
        var width = asset.Width;
        var height = asset.Height;
        var target = dubLanguage ?? keepLanguages.FirstOrDefault() ?? "und";
        DubbingInfo dubbing = new(target, "unknown", null, []);

        if (asset.Kind == "disc")
        {
            findings.Add(new("disc", "Проверить структуру диска перед переносом в MKV",
                "Нужен выбор фильма или эпизодов, версии, ракурса, глав и языков. Самая длинная программа может быть сборником. Содержимое диска не проверялось.", "medium"));
            return new(container, codec, width, height, findings, "Дисковая структура. Потоки не исследовались.", Dubbing: dubbing);
        }

        if (asset.Kind == "movie")
        {
            CheckLayout(asset, findings);
            if (asset.HasLocalTrailer == false)
                findings.Add(new("trailer", "Jellyfin не видит локальный трейлер",
                    "Проверьте наличие файла и его привязку к фильму. Ссылка на внешний ролик не обеспечивает показ в карусели.", "high"));
        }

        var root = probe?.RootElement ?? default;
        var streams = Children(root, "streams");
        var videos = streams.Where(s => Text(s, "codec_type") == "video" && !Flag(s, "attached_pic")).ToArray();
        var audio = streams.Where(s => Text(s, "codec_type") == "audio").ToArray();
        var subtitles = streams.Where(s => Text(s, "codec_type") == "subtitle").ToArray();
        if (probe is null)
            findings.Add(new("probe", "Потоки файла не проверены",
                "Доступны только данные Jellyfin. Проверьте ffprobe, формат и права на чтение. Отсутствие результата не означает повреждение файла.", "low"));
        else if (videos.Length == 0)
            findings.Add(new("probe", "Не найден видеопоток",
                "Уточните тип файла и его доступность. Встроенная обложка не считается видео.", "medium"));

        var video = videos.FirstOrDefault();
        codec = Code(Text(video, "codec_name")) ?? codec;
        width = Dimension(video, "width") ?? width;
        height = Dimension(video, "height") ?? height;
        var format = Field(root, "format");
        container = Text(format, "format_name") switch
        {
            "matroska,webm" => "mkv",
            "mov,mp4,m4a,3gp,3g2,mj2" => "mp4",
            var name => Code(name) ?? container
        };
        var duration = Number(format, "duration") ?? asset.DurationSeconds;
        var bitrate = Number(format, "bit_rate") ?? asset.Bitrate;
        if (duration is > 0 && asset.SizeBytes is > 0)
            bitrate = Math.Max(bitrate ?? 0, asset.SizeBytes.Value * 8d / duration.Value);
        var hdr = Hdr(video, asset.Hdr);
        if (asset.Kind == "trailer")
            CheckTrailer(asset, container, codec, width, height, bitrate, duration, audio, subtitles, hdr, probe != null, findings);
        else if (videos.Length > 0)
            CheckVideo(asset, video, videos.Length, codec, height, duration, hdr, findings);
        var summary = new List<string>();
        if (codec != null) summary.Add(codec.ToUpperInvariant());
        if (width is > 0 && height is > 0) summary.Add($"{width}×{height}");
        if (hdr != null) summary.Add(hdr);
        if (bitrate is > 0 and < 1e12) summary.Add(FormattableString.Invariant($"{bitrate.Value / 1e6:F2} Мбит/с"));
        TrackInfo[]? sound = null, captions = null;
        if (probe != null)
        {
            sound = audio.Select(Track).ToArray();
            captions = subtitles.Select(Track).ToArray();
            // A local trailer may have a different original language from its parent film.
            dubbing = Dubbing(sound, target, asset.Kind == "trailer" ? null : Language(asset.OriginalLanguage));
            CheckTracks(asset, sound, captions, keepLanguages, findings, summary, dubbing);
        }
        else summary.Add("Только сведения Jellyfin");
        if (asset.ExternalSubtitleCount is > 0) summary.Add($"Внешние субтитры ×{asset.ExternalSubtitleCount}");
        if (asset.Kind == "movie" && asset.HasLocalTrailer == true) summary.Add("Есть локальный трейлер");
        var media = new MediaDetails(hdr, bitrate is > 0 and < 1e12 ? (long)bitrate.Value : null,
            duration, asset.HasLocalTrailer, asset.ExternalSubtitleCount, sound, captions);
        return new(container, codec, width, height, findings, string.Join(" · ", summary), media, dubbing);
    }

    private static void CheckVideo(Asset asset, JsonElement video, int videoCount, string? codec, int? height,
        double? duration, string? hdr, List<Advice> findings)
    {
        if (hdr != null || videoCount > 1)
        {
            findings.Add(new("video", "Сохранить исходное видео",
                (hdr ?? "Несколько видеопотоков") + ". При перекодировании можно потерять цветовые данные или дополнительные слои. Нужна проверка на целевых устройствах.", "high"));
            return;
        }
        if (codec is not ("h264" or "vc1" or "mpeg2video" or "mpeg4") || height is not > 0) return;
        var rate = Number(video, "bit_rate");
        // A hypothetical comparison, not a prediction based on container bitrate.
        // No reduction is attributed to the audio, subtitles or attachments.
        var target = height > 1080 ? 20 : height > 720 ? 8 : 4;
        if (rate is > 0 && rate > target * 1_250_000d && duration is > 0 && asset.SizeBytes is > 0
            && rate.Value * duration.Value / 8 <= asset.SizeBytes.Value)
        {
            var difference = (rate.Value - target * 1_000_000d) * duration.Value / 8 / GiB;
            if (difference < 0.5) return;
            findings.Add(new("video", "Сравнить с HEVC на пробных фрагментах",
                FormattableString.Invariant($"Если снизить видеобитрейт с {rate.Value / 1e6:F1} до {target} Мбит/с, при тех же дорожках разница составит около {difference:F1} ГиБ. ") +
                "Это сценарий, а не замер. Качество, время кодирования и прямое воспроизведение нужно проверить.", "low"));
        }
        else if (rate is null && asset.SizeBytes >= 8 * GiB)
            findings.Add(new("video", "Уточнить размер видеопотока",
                "У крупного файла неизвестен битрейт самого видео. Размер может объясняться звуковыми дорожками. До пробы HEVC экономия неизвестна.", "low"));
    }

    private static void CheckTrailer(Asset asset, string? container, string? codec, int? width, int? height,
        double? bitrate, double? duration, JsonElement[] audio, JsonElement[] subtitles, string? hdr, bool probed, List<Advice> findings)
    {
        var issues = new List<string>();
        var native = container is "mp4" or "m4v" or "mov";
        var playableVideo = codec is "h264" or "hevc";
        var playableAudio = audio.Any(s => Code(Text(s, "codec_name")) is "aac" or "alac" or "ac3" or "eac3" or "mp3");
        if (container != null && !native) issues.Add("контейнер вне профиля карусели");
        if (codec != null && !playableVideo) issues.Add("видеокодек вне профиля");
        if (probed && !playableAudio) issues.Add("нет совместимой звуковой дорожки");
        if (bitrate > 6_000_000) issues.Add("суммарный битрейт выше 6 Мбит/с");
        if (height > 1080 || width > 1920) issues.Add("разрешение выше целевых 1080p");
        if (asset.SizeBytes > 96 * MiB) issues.Add("вход для Top Shelf больше 96 МиБ");
        if (duration > 600) issues.Add("длительность больше 10 минут для Top Shelf");
        if (hdr != null) issues.Add(hdr);
        if (audio.Length > 1 || subtitles.Length > 0) issues.Add($"аудиодорожек {audio.Length}, субтитров {subtitles.Length}");
        if (issues.Count == 0) return;
        var action = !native && playableVideo && playableAudio && hdr == null && bitrate <= 6_000_000
            ? "Сначала проверить перенос совместимых потоков в MP4 без перекодирования."
            : "Проверить старт и выбор дорожек. Для отдельной копии рассмотреть MP4 faststart, H.264 SDR до 1080p, AAC стерео.";
        findings.Add(new("trailer", "Проверить трейлер для карусели и Top Shelf",
            string.Join(", ", issues) + ". " + action + " Оригинал сохранить.", probed ? "medium" : "low"));
    }

    private static string? Hdr(JsonElement video, string? declared)
    {
        var side = Children(video, "side_data_list");
        var label = declared?.ToUpperInvariant() ?? "";
        if (label.Contains("DOVI") || label.Contains("DOLBY") || label.StartsWith("DV", StringComparison.Ordinal)
            || side.Any(s => Text(s, "side_data_type")?.Contains("DOVI", StringComparison.OrdinalIgnoreCase) == true
                || Field(s, "dv_profile").ValueKind == JsonValueKind.Number)) return "Dolby Vision";
        if (label.Contains("HDR10+") || label.Contains("HDR10PLUS")
            || side.Any(s => Text(s, "side_data_type")?.Contains("2094-40", StringComparison.OrdinalIgnoreCase) == true)) return "HDR10+";
        if (label.Contains("HDR") || label.Contains("HLG") || Text(video, "color_transfer") is "smpte2084" or "arib-std-b67") return "HDR";
        return Text(video, "color_primaries") == "bt2020" ? "Широкий цветовой охват BT.2020" : null;
    }

    private static JsonElement Field(JsonElement obj, string name) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(name, out var value) ? value : default;
    private static JsonElement[] Children(JsonElement obj, string name) =>
        Field(obj, name) is { ValueKind: JsonValueKind.Array } array ? array.EnumerateArray().ToArray() : [];
    private static string? Text(JsonElement obj, string name) =>
        Field(obj, name) is { ValueKind: JsonValueKind.String } text ? text.GetString() : null;
    private static bool Flag(JsonElement stream, string name) => Field(Field(stream, "disposition"), name).ToString() == "1";
    private static double? Number(JsonElement obj, string name) =>
        double.TryParse(Field(obj, name).ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var n)
            && double.IsFinite(n) && n > 0 ? n : null;
    private static int? Dimension(JsonElement obj, string name) => Number(obj, name) is double value && value <= 65536
        ? (int)value : null;
    private static string? Code(string? value) => value is { Length: > 0 and <= 32 }
        && value.All(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '-') ? value.ToLowerInvariant() : null;
}
