using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Mediaflow.Optimizer;

public static partial class Analyzer
{
    private static void CheckLayout(Asset asset, List<Advice> findings)
    {
        var path = asset.Path;
        if (!Path.IsPathFullyQualified(path) || Path.GetDirectoryName(path) is not { } folder) return;
        var stem = Path.GetFileNameWithoutExtension(path);
        var folderName = Path.GetFileName(folder);
        var checks = new List<string>();
        if (Missing(Path.ChangeExtension(path, ".nfo")) && Missing(Path.Combine(folder, "movie.nfo")))
            checks.Add("Проверьте .nfo с именем фильма или movie.nfo. Файл с другим именем мог остаться незамеченным.");

        if (asset.Root is { Length: > 0 } root && Path.IsPathFullyQualified(root))
        {
            var relative = Path.GetRelativePath(root, path);
            var parts = relative.Split(Path.DirectorySeparatorChar);
            var first = stem.EnumerateRunes().FirstOrDefault();
            if (parts.Length >= 1 && parts[0] != ".." && Rune.IsLetter(first))
            {
                var letter = Rune.ToUpperInvariant(first).ToString();
                var grouped = parts.Length == 3 && string.Equals(parts[0], letter, StringComparison.OrdinalIgnoreCase);
                var matching = parts.Length >= 2 && (stem == folderName ||
                    (stem.StartsWith(folderName, StringComparison.Ordinal) && stem.Length > folderName.Length &&
                     " ._-[".Contains(stem[folderName.Length])));
                if (!grouped || !matching)
                {
                    checks.Add("Сверьте букву, папку фильма и имя файла. Варианты фильма и суффиксы требуют ручной проверки.");
                    if (stem.Length <= 100 && stem.IndexOfAny(['<','>',':','"','/','\\','|','?','*']) == -1
                        && stem.All(c => !char.IsControl(c) && char.GetUnicodeCategory(c) != UnicodeCategory.Format)
                        && Code(Path.GetExtension(path).TrimStart('.')) is { } ext)
                    {
                        var title = matching ? folderName : stem;
                        checks.Add($"Пример по текущему имени — {letter}/{title}/{stem}.{ext}. Совпадения путей не проверялись.");
                    }
                }
            }
        }
        if (checks.Count > 0)
            findings.Add(new("path", "Проверить оформление папки фильма", string.Join(" ", checks), "medium"));
    }

    // Permission and mount errors do not establish that a sidecar is missing.
    private static bool Missing(string path)
    {
        try { _ = File.GetAttributes(path); return false; }
        catch (FileNotFoundException) { return true; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return false; }
    }

    private static readonly Dictionary<string, string> Languages = BuildLanguages();

    private static Dictionary<string, string> BuildLanguages()
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var culture in CultureInfo.GetCultures(CultureTypes.NeutralCultures))
        {
            var iso = culture.ThreeLetterISOLanguageName;
            if (iso.Length != 3 || iso == "ivl") continue;
            map[culture.TwoLetterISOLanguageName] = iso;
            map[iso] = iso;
        }
        foreach (var pair in new[] { "ru:rus", "en:eng", "de:deu", "fr:fra", "es:spa", "ja:jpn", "zh:zho",
            "ger:deu", "fre:fra", "chi:zho", "cze:ces", "dut:nld", "gre:ell", "rum:ron" })
        {
            var codes = pair.Split(':');
            map[codes[0]] = map[codes[1]] = codes[1];
        }
        return map;
    }

    internal static string? Language(string? value) => value is { Length: > 0 and <= 35 }
        ? Languages.GetValueOrDefault(value.Trim().Split('-', '_')[0]) : null;

    // Only expose normalized technical fields and a fixed set of labels. A stream
    // title can contain private paths, release credits or untrusted markup.
    private static TrackInfo Track(JsonElement stream)
    {
        bool sound = Text(stream, "codec_type") == "audio";
        var tags = Field(stream, "tags");
        var lang = Language(Text(tags, "language"));
        var title = Text(tags, "title")?.ToLowerInvariant() ?? "";
        var profile = Text(stream, "profile")?.ToLowerInvariant() ?? "";
        var codec = Code(Text(stream, "codec_name"));
        var flags = new List<string>();
        if (Flag(stream, "default")) flags.Add("default");
        if (Flag(stream, "forced")) flags.Add("forced");
        if (Flag(stream, "hearing_impaired") || title.Contains("sdh")) flags.Add("SDH");
        var description = Flag(stream, "visual_impaired") || title.Contains("audio description") || title.Contains("тифло");
        var comment = Flag(stream, "comment") || title.Contains("commentary") || Regex.IsMatch(title, @"\bкомментар");
        var original = Flag(stream, "original") || Regex.IsMatch(title, @"\b(original|оригинал)\b");
        var voiceOver = sound && Regex.IsMatch(title, @"закадров|\b(mvo|dvo|avo|vo|voice[ -]?over)\b");
        if (description) flags.Add("AD");
        if (comment) flags.Add("комментарий");
        if (voiceOver) flags.Add("закадровый");
        if (original) flags.Add("оригинал");
        var dub = sound && !description && !comment && !original && !voiceOver &&
            (Flag(stream, "dub") || Regex.IsMatch(title, @"\b(dub|dubbed|дубляж|дублированн(ый|ая|ое)|дублировано)\b")) &&
            !Regex.IsMatch(title, @"\b(не|без|no|not|non)[\s-]+(дубл|dub)|дубляж\s+(отсутствует|нет)");
        if (dub) flags.Add("дубляж");
        if (codec is "truehd" or "flac" or "alac" || profile.Contains("dts-hd ma")) flags.Add("lossless");
        if (title.Contains("atmos") || profile.Contains("atmos")) flags.Add("Atmos?");
        var rate = Number(stream, "bit_rate");
        var channels = Number(stream, "channels");
        return new(lang, codec, sound && channels is > 0 and <= 64 ? (int)channels.Value : null,
            rate is > 0 and <= int.MaxValue ? (int)rate.Value : null, flags.ToArray());
    }

    private static DubbingInfo Dubbing(TrackInfo[] audio, string target, string? original)
    {
        var language = Language(target);
        var defaults = audio.Select((t, i) => t.Flags.Contains("default") ? i + 1 : 0).Where(i => i != 0).ToArray();
        DubbingInfo State(string state, int? position = null) => new(language ?? target, state, position, defaults);
        if (language == null) return State("unknown");
        // Audio order is independent of video/subtitle stream indices, default flags
        // and any client/user-specific playback selection.
        var index = Array.FindIndex(audio, t => t.Language == language && t.Flags.Contains("дубляж"));
        if (index >= 0) return State(index == 0 ? "present" : "later", index + 1);
        var candidates = audio.Where(t => !t.Flags.Any(f => f is "AD" or "комментарий" or "закадровый")).ToArray();
        if (candidates.Any(t => t.Language == language && (original == language || t.Flags.Contains("оригинал"))))
            return State("original");
        if (candidates.Any(t => t.Language == null || t.Language == language)) return State("unknown");
        return State("absent");
    }

    private static void CheckTracks(Asset asset, TrackInfo[] audio, TrackInfo[] subtitles, string[] keepLanguages,
        List<Advice> findings, List<string> summary, DubbingInfo dubbing)
    {
        var original = Language(asset.OriginalLanguage);
        var kept = keepLanguages.Select(Language).ToHashSet();
        var manual = 0;
        var other = 0;
        var ordinal = 0;
        var notes = new List<string>();
        summary.Add($"Аудио ×{audio.Length}, встроенные субтитры ×{subtitles.Length}");
        foreach (var track in audio.Concat(subtitles))
        {
            var sound = ordinal < audio.Length;
            var (lang, codec, channels, _, flags) = track;
            var only = (sound ? audio.Length : subtitles.Length) == 1;
            var unknown = lang == null || (sound && original == null && !flags.Contains("оригинал"));
            var outside = kept.Count > 0 && !kept.Contains(null) && !kept.Contains(lang) && original != lang;
            if (unknown || only || flags.Length > 0 && outside) manual++;
            else if (outside) other++;
            if (ordinal++ < 12)
            {
                var layout = channels != null ? $" {channels} кан." : "";
                notes.Add($"{(sound ? "Аудио" : "Субтитры")} {lang ?? "?"} {codec ?? "?"}{layout} " + string.Join(" ", flags));
            }
        }
        if (ordinal > notes.Count) notes.Add($"Ещё дорожек ×{ordinal - notes.Count}");
        if (notes.Count > 0) summary.Add(string.Join(", ", notes.Select(s => s.Trim())));
        if (audio.Length == 0)
            findings.Add(new("tracks", "Проверить наличие звука",
                "Встроенные аудиодорожки не обнаружены. Проверьте внешние дорожки и воспроизведение.", "medium"));
        else if (dubbing.State == "later" ||
            (other + manual > 0 && (audio.Length > 1 || subtitles.Length > 0 || audio[0].Language == null)))
        {
            var detail = new List<string>();
            if (dubbing.State == "later")
                detail.Add($"Дубляж {dubbing.Language.ToUpperInvariant()} стоит на позиции №{dubbing.Position}. Плеер может выбирать другую дорожку.");
            if (original == null) detail.Add("Язык оригинала не подтверждён.");
            if (other > 0) detail.Add($"Вне списка предпочитаемых языков — {other}. Сравните назначение, каналы и качество.");
            if (manual > 0) detail.Add($"Требуют ручной проверки — {manual}. Сохраните единственные, неопознанные и специальные варианты.");
            if (asset.ExternalSubtitleCount is > 0) detail.Add("Отдельно проверьте внешние субтитры.");
            findings.Add(new("tracks", "Сверить языки и назначение дорожек", string.Join(" ", detail), "medium"));
        }
    }
}
