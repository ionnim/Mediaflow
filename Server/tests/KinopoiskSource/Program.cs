using System.Net;
using System.Text;
using Mediaflow.Plugin.Imports;

const string id = "900000000000001";
const string header = "title_ru,title_orig,year,rating,date,film_url,film_id\r\n";
var first = new Uri(KinopoiskSource.Origin, $"user/{id}/votes/list/");
var next = new Uri(first, "page/2/");
const string movie = "<table class='ratings'><tr class='js-rating-item'><td><a class='js-tooltip' href='/film/90000001/'>Fixture</a></td><td class='rating'>7</td></tr></table>";
const string show = "<div class='profileFilmsList'><div class='item'><div class='info'><div class='nameRus'><a href='/series/90000002/'>Fixture</a></div></div><div class='myVote'>9</div></div></div>";
var paged = movie + $"<div class='navigator'><a rel='next' href='{next.AbsolutePath}'>»</a></div>";
using var http = new HttpClient(new FixtureHttp([first, next], [paged, show]));
var votes = await KinopoiskSource.Download(http, id, CancellationToken.None);
Check(votes.Rows == 2 && votes.Ratings[new("90000001", false)] == 7 && votes.Ratings[new("90000002", true)] == 9);
var csv = header + "\"test, title\r\nsecond line\",,,10,,https://www.kinopoisk.ru/series/90000002/,\r\n";
Check(KinopoiskSource.ReadCsv(Encoding.UTF8.GetBytes("\uFEFF" + csv)).Ratings[new("90000002", true)] == 10);
var conflict = KinopoiskSource.ReadCsv(Encoding.UTF8.GetBytes(csv + ",,,2,,https://www.kinopoisk.ru/series/90000002/,90000002\n"));
Check(conflict.Duplicates == 1 && conflict.Ratings.Values.Single() == 0);
var bad = new KinopoiskVotes();
bad.Add("https://example.org/film/90000001/", "90000001", "7");
bad.Add("/film/90000001/", "90000009", "7");
bad.Add("/film/90000001/", "90000001", "11");
Check(bad.Invalid == 3 && bad.Ratings.Count == 0);
Check(KinopoiskSource.ReadCsv(Encoding.UTF8.GetBytes(header)).Rows == 0);
Expect("invalidCsv", () => KinopoiskSource.ReadCsv(Encoding.UTF8.GetBytes(header + "\"unclosed")));
Expect("invalidCsv", () => KinopoiskSource.ReadCsv([0xff, 0xff]));
Expect("tooLarge", () => KinopoiskSource.ReadCsv(new byte[KinopoiskSource.MaxCsvBytes + 1]));
Expect("sourceUnavailable", () => KinopoiskSource.ReadPage("<form class='smart-captcha'></form>", first, first, new()));
Expect("sourceUnavailable", () => KinopoiskSource.ReadPage("<div>Private profile</div>", first, first, new()));
Expect("sourceChanged", () => KinopoiskSource.ReadPage(movie + "<div class='navigator'><a rel='next' href='https://example.org/'>Next</a></div>", first, first, new()));
Check(!KinopoiskSource.ValidId("１２３") && !KinopoiskSource.ValidId("nickname") && !KinopoiskSource.ValidId("01"));
Console.WriteLine("Both HTML layouts, two pages, CSV quoting and encoding, ID/type validation, conflicts, limits, private profile, CAPTCHA and pagination origin passed.");

static void Check(bool success) { if (!success) throw new InvalidOperationException("Fixture expectation failed"); }
static void Expect(string code, Action action)
{
    try { action(); }
    catch (ImportSourceException ex) when (ex.Message == code) { return; }
    throw new InvalidOperationException("Expected " + code);
}
internal sealed class FixtureHttp(Uri[] urls, string[] pages) : HttpMessageHandler
{
    private int _page;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
    {
        if (request.RequestUri != urls[_page] || request.Headers.Contains("Cookie")) throw new InvalidOperationException();
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(pages[_page++]) });
    }
}
