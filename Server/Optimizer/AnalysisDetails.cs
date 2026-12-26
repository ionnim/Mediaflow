using System.Globalization;
using System.Text;
using System.Text.Json;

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

    private static string? Language(string? value) => value is { Length: > 0 and <= 35 }
        ? Languages.GetValueOrDefault(value.Trim().Split('-', '_')[0]) : null;

    private static void CheckTracks(Asset asset, JsonElement[] audio, JsonElement[] subtitles, string[] keepLanguages,
        List<Advice> findings, List<string> summary)
    {
        var original = Language(asset.OriginalLanguage);
        var kept = keepLanguages.Select(Language).ToHashSet();
        var manual = 0;
        var other = 0;
        var ordinal = 0;
        var notes = new List<string>();
        summary.Add($"Аудио ×{audio.Length}, встроенные субтитры ×{subtitles.Length}");
        foreach (var stream in audio.Concat(subtitles))
        {
            var sound = Text(stream, "codec_type") == "audio";
            var tags = Field(stream, "tags");
            var lang = Language(Text(tags, "language"));
            var title = Text(tags, "title")?.ToLowerInvariant() ?? "";
            var profile = Text(stream, "profile")?.ToLowerInvariant() ?? "";
            var codec = Code(Text(stream, "codec_name"));
            var flags = new List<string>();
            if (Flag(stream, "default")) flags.Add("default");
            if (Flag(stream, "forced")) flags.Add("forced");
            if (Flag(stream, "hearing_impaired") || title.Contains("sdh")) flags.Add("SDH");
            if (Flag(stream, "visual_impaired") || title.Contains("audio description") || title.Contains("тифло")) flags.Add("AD");
            if (Flag(stream, "comment") || title.Contains("commentary") || title.Contains("комментар")) flags.Add("комментарий");
            if (Flag(stream, "dub") || title.Contains("дубляж")) flags.Add("дубляж");
            if (Flag(stream, "original")) flags.Add("оригинал");
            if (codec is "truehd" or "flac" or "alac" || profile.Contains("dts-hd ma")) flags.Add("lossless");
            if (title.Contains("atmos") || profile.Contains("atmos")) flags.Add("Atmos?");
            var only = (sound ? audio.Length : subtitles.Length) == 1;
            var unknown = lang == null || (sound && original == null && !Flag(stream, "original"));
            var outside = kept.Count > 0 && !kept.Contains(null) && !kept.Contains(lang) && original != lang;
            if (unknown || only || flags.Count > 0 && outside) manual++;
            else if (outside) other++;
            if (ordinal++ < 12)
            {
                // Never echo arbitrary stream titles or tags into the report.
                var channels = Number(stream, "channels");
                var layout = sound && channels is > 0 and <= 64 ? $" {channels} кан." : "";
                notes.Add($"{(sound ? "Аудио" : "Субтитры")} {lang ?? "?"} {codec ?? "?"}{layout} " + string.Join(" ", flags));
            }
        }
        if (ordinal > notes.Count) notes.Add($"Ещё дорожек ×{ordinal - notes.Count}");
        if (notes.Count > 0) summary.Add(string.Join(", ", notes.Select(s => s.Trim())));
        if (audio.Length == 0)
            findings.Add(new("tracks", "Проверить наличие звука",
                "Встроенные аудиодорожки не обнаружены. Проверьте внешние дорожки и воспроизведение.", "medium"));
        else if (other + manual > 0 && (audio.Length > 1 || subtitles.Length > 0 || Language(Text(Field(audio[0], "tags"), "language")) == null))
        {
            var detail = new List<string>();
            if (original == null) detail.Add("Язык оригинала не подтверждён.");
            if (other > 0) detail.Add($"Вне списка предпочитаемых языков — {other}. Сравните назначение, каналы и качество.");
            if (manual > 0) detail.Add($"Требуют ручной проверки — {manual}. Сохраните единственные, неопознанные и специальные варианты.");
            if (asset.ExternalSubtitleCount is > 0) detail.Add("Отдельно проверьте внешние субтитры.");
            findings.Add(new("tracks", "Сверить языки и назначение дорожек", string.Join(" ", detail), "medium"));
        }
    }
}
