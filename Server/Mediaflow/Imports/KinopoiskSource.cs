using System.Globalization;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using HtmlAgilityPack;
using Microsoft.VisualBasic.FileIO;

namespace Mediaflow.Plugin.Imports;

internal readonly record struct KinopoiskTitle(string Id, bool Series);
internal sealed record KinopoiskTitleDetails(string? Title, string? OriginalTitle, int? Year);
internal sealed class ImportSourceException(string code) : Exception(code);

internal sealed class KinopoiskVotes
{
    internal readonly Dictionary<KinopoiskTitle, int> Ratings = new();
    internal readonly Dictionary<KinopoiskTitle, KinopoiskTitleDetails> Details = new();
    internal int Invalid { get; private set; }
    internal int Duplicates { get; private set; }
    internal int Rows { get; private set; }

    internal void Add(string? url, string? id, string? score, string? name = null, string? originalName = null, string? year = null)
    {
        if (++Rows > 10_000) throw new ImportSourceException("tooLarge");
        if (!Uri.TryCreate(KinopoiskSource.Origin, url, out var link) || !KinopoiskSource.IsTitleHost(link))
        {
            Invalid++;
            return;
        }
        var parts = link.AbsolutePath.Trim('/').Split('/');
        if (parts.Length != 2 || parts[0] is not ("film" or "series") || !KinopoiskSource.ValidId(parts[1]) ||
            (!string.IsNullOrEmpty(id) && parts[1] != id) || !int.TryParse(score, NumberStyles.None,
                CultureInfo.InvariantCulture, out var rating) || rating is < 1 or > 10)
        {
            Invalid++;
            return;
        }
        var title = new KinopoiskTitle(parts[1], parts[0] == "series");
        var (displayName, releaseYear) = KinopoiskSource.ReadName(name, year);
        var (original, originalYear) = KinopoiskSource.ReadName(originalName, null);
        var details = new KinopoiskTitleDetails(displayName, original, releaseYear ?? originalYear);
        if (Details.TryGetValue(title, out var saved))
            details = new(saved.Title ?? details.Title, saved.OriginalTitle ?? details.OriginalTitle, saved.Year ?? details.Year);
        Details[title] = details;
        if (!Ratings.TryAdd(title, rating))
        {
            Duplicates++;
            // Conflicting source rows never select a winner, even on a later repetition.
            if (Ratings[title] != rating) Ratings[title] = 0;
        }
    }
}

// Adapter for cododel/kinopoisk-rates-exporter @ 17e5c78 (MIT, see Notices).
internal static class KinopoiskSource
{
    internal const int MaxCsvBytes = 2 * 1024 * 1024;
    internal static readonly Uri Origin = new("https://www.kinopoisk.ru/");
    private static readonly string[] Header = ["title_ru", "title_orig", "year", "rating", "date", "film_url", "film_id"];
    internal static bool ValidId(string? id) => id is { Length: > 0 and <= 16 } && id[0] != '0' && id.All(char.IsAsciiDigit);
    internal static bool IsTitleHost(Uri url) => url.Scheme == "https" && url.IsDefaultPort && url.UserInfo.Length == 0
        && url.Host is "www.kinopoisk.ru" or "kinopoisk.ru";

    internal static KinopoiskVotes ReadCsv(byte[] bytes)
    {
        if (bytes.Length > MaxCsvBytes) throw new ImportSourceException("tooLarge");
        try
        {
            var csv = new UTF8Encoding(false, true).GetString(bytes).TrimStart('\uFEFF');
            using var parser = new TextFieldParser(new StringReader(csv)) { TrimWhiteSpace = false };
            parser.SetDelimiters(",");
            if (parser.EndOfData || parser.ReadFields() is not { } header || !header.SequenceEqual(Header))
                throw new ImportSourceException("invalidCsv");
            var votes = new KinopoiskVotes();
            while (!parser.EndOfData)
            {
                if (parser.ReadFields() is not { Length: 7 } row) throw new ImportSourceException("invalidCsv");
                votes.Add(row[5], row[6], row[3], row[0], row[1], row[2]);
            }
            return votes;
        }
        catch (Exception ex) when (ex is MalformedLineException or DecoderFallbackException)
        {
            throw new ImportSourceException("invalidCsv");
        }
    }

    internal static async Task<KinopoiskVotes> Download(HttpClient http, string id, CancellationToken token)
    {
        if (!ValidId(id)) throw new ImportSourceException("invalidId");
        var first = new Uri(Origin, $"user/{id}/votes/list/");
        Uri? next = first;
        var visited = new HashSet<Uri>();
        var votes = new KinopoiskVotes();
        int bytesRead = 0;
        while (next != null)
        {
            if (visited.Count >= 60) throw new ImportSourceException("tooLarge");
            if (!visited.Add(next)) throw new ImportSourceException("sourceChanged");
            if (visited.Count > 1) await Task.Delay(TimeSpan.FromSeconds(1), token);
            using var response = await http.GetAsync(next, HttpCompletionOption.ResponseHeadersRead, token);
            if (response.StatusCode != HttpStatusCode.OK) throw new ImportSourceException("sourceUnavailable");
            const int pageLimit = 2 * 1024 * 1024;
            if (response.Content.Headers.ContentLength > pageLimit) throw new ImportSourceException("tooLarge");
            await response.Content.LoadIntoBufferAsync(pageLimit, token);
            var bytes = await response.Content.ReadAsByteArrayAsync(token);
            bytesRead += bytes.Length;
            if (bytesRead > 16 * 1024 * 1024) throw new ImportSourceException("tooLarge");
            var charset = response.Content.Headers.ContentType?.CharSet?.Trim('"');
            // The older ratings table can be served in Windows-1251.
            var html = charset?.ToLowerInvariant() is "windows-1251" or "cp1251" ||
                (charset == null && Encoding.ASCII.GetString(bytes, 0, Math.Min(bytes.Length, 4096)).Contains("windows-1251", StringComparison.OrdinalIgnoreCase))
                ? CodePagesEncodingProvider.Instance.GetEncoding(1251)!.GetString(bytes) : Encoding.UTF8.GetString(bytes);
            int previousRows = votes.Rows;
            next = ReadPage(html, next, first, votes);
            if (visited.Count > 1 && votes.Rows == previousRows) throw new ImportSourceException("sourceChanged");
        }
        return votes;
    }

    internal static Uri? ReadPage(string html, Uri page, Uri first, KinopoiskVotes votes)
    {
        if (new[] { "confirm_captcha", "confirm-captcha", "checkbox-captcha-form", "smart-captcha" }
            .Any(s => html.Contains(s, StringComparison.OrdinalIgnoreCase))) throw new ImportSourceException("sourceUnavailable");
        var doc = new HtmlDocument { OptionMaxNestedChildNodes = 128 };
        doc.LoadHtml(html);
        var root = doc.DocumentNode;
        var table = root.Descendants("table").FirstOrDefault(n => n.HasClass("ratings") || n.HasClass("js-ratings"));
        var list = table ?? WithClass(root, "div", "profileFilmsList") ?? throw new ImportSourceException("sourceUnavailable");
        var rows = list.Descendants(table == null ? "div" : "tr").Where(n => n.HasClass(table == null ? "item" : "js-rating-item"));
        int before = votes.Rows;
        foreach (var row in rows)
        {
            var link = table == null ? WithClass(row, "div", "nameRus")?.Descendants("a").FirstOrDefault() : WithClass(row, "a", "js-tooltip");
            string? rating = table == null ? null : Content(WithClass(row, "td", "rating"));
            if (table == null)
            {
                rating = new[] { "vote", "myVote", "show_vote" }.Select(c => Content(WithClass(row, "div", c)))
                    .FirstOrDefault(s => !string.IsNullOrEmpty(s) && s.All(char.IsAsciiDigit));
                if (rating == null)
                {
                    var script = row.Descendants("script").FirstOrDefault(n => n.InnerText.Contains("ur_data.push", StringComparison.Ordinal));
                    if (script != null) rating = Regex.Match(script.InnerText, @"\brating:\s*'([0-9]{1,2})'", RegexOptions.CultureInvariant).Groups[1].Value;
                }
            }
            var original = Content(table == null ? WithClass(row, "div", "nameEng") :
                WithClass(row, "span", "gray") ?? WithClass(row, "span", "nameEng"));
            var year = Content(row.Descendants().FirstOrDefault(n => n.HasClass("year") || n.HasClass("releaseYear")));
            if (table != null && original != null)
            {
                var extra = Regex.Match(original, @"\A(.*),\s*([0-9]{4})(?:\s*[-–—]\s*(?:[0-9]{4}|\.\.\.|…)?)?\z");
                if (extra.Success)
                {
                    original = extra.Groups[1].Value;
                    year ??= extra.Groups[2].Value;
                }
            }
            votes.Add(link?.GetAttributeValue("href", ""), null, rating, Content(link), original, year);
        }
        var pager = root.Descendants("div").FirstOrDefault(n => n.HasClass("paginator") || n.HasClass("navigator"));
        if (pager == null) return null;
        var links = pager.Descendants("a").ToArray();
        var forward = links.FirstOrDefault(n => n.GetAttributeValue("rel", "") == "next" || Content(n)?.ToLowerInvariant() is "вперёд" or "вперед" or "»");
        if (forward == null)
        {
            var current = pager.Descendants().FirstOrDefault(n => n.HasClass("current") || n.HasClass("active"))
                ?? WithClass(pager, "ul", "list")?.Descendants("span").FirstOrDefault();
            if (int.TryParse(Content(current), out var number))
                forward = links.FirstOrDefault(n => int.TryParse(Content(n), out var other) && other == number + 1);
            else if (links.Any(n => int.TryParse(Content(n), out _))) throw new ImportSourceException("sourceChanged");
        }
        if (forward == null) return null;
        if (before == votes.Rows || !Uri.TryCreate(page, HtmlEntity.DeEntitize(forward.GetAttributeValue("href", "")), out var next)
            || next.GetLeftPart(UriPartial.Authority) != first.GetLeftPart(UriPartial.Authority)
            || !next.AbsolutePath.StartsWith(first.AbsolutePath, StringComparison.Ordinal) || next.Fragment is not ("" or "#list")
            || !Regex.IsMatch(next.AbsolutePath[first.AbsolutePath.Length..], @"\A(?:[a-z0-9_-]+/)*\z")
            || (next.Query.Length > 0 && !Regex.IsMatch(next.Query, @"\A\?page=[1-9][0-9]{0,3}\z")))
            throw new ImportSourceException("sourceChanged");
        // Kinopoisk's pager scrolls to the list after navigation. A fragment is not part of the HTTP resource.
        return next.Fragment.Length == 0 ? next : new UriBuilder(next) { Fragment = "" }.Uri;
    }

    internal static (string? Name, int? Year) ReadName(string? value, string? year)
    {
        static int? ParseYear(string? text) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out var n)
            && n is >= 1870 and <= 2199 ? n : null;

        var explicitYear = Regex.Match(year?.Trim() ?? "", @"\A([0-9]{4})(?:\s*[-–—]\s*(?:[0-9]{4}|\.\.\.|…)?)?\z").Groups[1].Value;
        var releaseYear = ParseYear(explicitYear);
        var name = Regex.Replace(value?.Trim() ?? "", @"\s+", " ");
        var suffix = Regex.Match(name, @"\s+\((?:(?:сериал|фильм)\s*,?\s*)?([0-9]{4})(?:\s*[-–—]\s*(?:[0-9]{4}|\.\.\.|…)?)?\)\z",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        if (suffix.Success && ParseYear(suffix.Groups[1].Value) is { } inferred)
        {
            releaseYear ??= inferred;
            name = name[..suffix.Index];
        }
        return (name.Length is > 0 and <= 200 && !name.Any(char.IsControl) ? name : null, releaseYear);
    }

    private static HtmlNode? WithClass(HtmlNode node, string tag, string css) => node.Descendants(tag).FirstOrDefault(n => n.HasClass(css));
    private static string? Content(HtmlNode? node) => node == null ? null : HtmlEntity.DeEntitize(node.InnerText).Trim();
}
