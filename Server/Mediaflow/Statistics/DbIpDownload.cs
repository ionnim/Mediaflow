using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using HtmlAgilityPack;

namespace Mediaflow.Plugin.Statistics;

// DB-IP publishes the current edition and the checksum of the uncompressed MMDB together.
// Read only the catalogue on most days. Never turn a URL from HTML into an arbitrary request.
internal sealed class DbIpDownload(HttpClient http)
{
    internal const string Catalogue = "https://db-ip.com/db/download/ip-to-city-lite";
    private const string Prefix = "https://download.db-ip.com/free/dbip-city-lite-";
    private const string Suffix = ".mmdb.gz";

    private async Task Fetch(string url, Stream target, long limit, CancellationToken ct)
    {
        using var response = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ct);
        response.EnsureSuccessStatusCode();
        if (response.Content.Headers.ContentLength > limit) throw new InvalidDataException();
        await GeoLiteDownload.Copy(await response.Content.ReadAsStreamAsync(ct), target, limit, ct);
    }

    private static (string Url, string Digest) Edition(string html)
    {
        var document = new HtmlDocument();
        document.LoadHtml(html);
        foreach (var link in document.DocumentNode.Descendants("a"))
        {
            var url = link.GetAttributeValue("href", "");
            if (url.Length != Prefix.Length + 7 + Suffix.Length || !url.StartsWith(Prefix, StringComparison.Ordinal)
                || !url.EndsWith(Suffix, StringComparison.Ordinal)) continue;
            var date = url.Substring(Prefix.Length, 7);
            if (!DateOnly.TryParseExact(date + "-01", "yyyy-MM-dd", CultureInfo.InvariantCulture,
                DateTimeStyles.None, out var first) || first > DateOnly.FromDateTime(DateTime.UtcNow.AddDays(1))) continue;
            var digest = link.SelectSingleNode("preceding::dl[1]/dt[normalize-space(.)='SHA1SUM']/following-sibling::dd[1]")
                ?.InnerText.Trim();
            if (digest is { Length: 40 } && digest.All(char.IsAsciiHexDigit))
                return (Prefix + date + Suffix, digest.ToUpperInvariant());
        }
        throw new InvalidDataException();
    }

    internal async Task<(bool Changed, string Digest)> Check(string? installed, string destination, CancellationToken ct)
    {
        using var page = new MemoryStream();
        await Fetch(Catalogue, page, 1024 * 1024, ct);
        var (url, digest) = Edition(Encoding.UTF8.GetString(page.ToArray()));
        if (digest == installed) return (false, digest);

        await using var archive = new FileStream(destination + ".gz", FileMode.Create, FileAccess.ReadWrite,
            FileShare.None, 65536, FileOptions.Asynchronous | FileOptions.DeleteOnClose);
        await Fetch(url, archive, GeoLiteDownload.Limit, ct);
        archive.Position = 0;
        await using var gzip = new GZipStream(archive, CompressionMode.Decompress);
        await using var output = new FileStream(destination, FileMode.Create, FileAccess.ReadWrite,
            FileShare.None, 65536, FileOptions.Asynchronous);
        await GeoLiteDownload.Copy(gzip, output, GeoLiteDownload.Limit, ct);
        output.Position = 0;
        // Transport trust comes from HTTPS on both fixed hosts. SHA1SUM checks file integrity.
        if (Convert.ToHexString(await SHA1.HashDataAsync(output, ct)) != digest) throw new InvalidDataException();
        return (true, digest);
    }
}
