using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Mediaflow.Plugin.Spotlight;
using Microsoft.Data.Sqlite;
using static Mediaflow.Plugin.Spotlight.SpotlightPeople;

static void Require(bool ok, string message)
{
    if (!ok) throw new Exception(message);
}
const long time = 2_000_000_000;
var ru = new NameKey(500, "ru");
var en = new NameKey(500, "en");
var actor = new Fact(Guid.NewGuid(), "Tom Cruise", null, "500", "nm129", "1962-07-03");
var peer = new Fact(Guid.NewGuid(), "Том Круз", null, "500", "nm129", actor.Birth);
Dictionary<NameKey, Fact> Plan(params Fact[] facts) =>
    Missing(facts.ToDictionary(x => x.Id), Group(facts, default));
Require(Plan(actor).ContainsKey(ru) && Plan(peer).ContainsKey(en), "wrong lookup direction");
Require(Plan(actor, peer).Count == 0 && Plan(actor with { Original = peer.Name }).Count == 0, "already localized");
Require(Plan(actor with { Tmdb = null }).Count == 0, "must have a TMDB ID");
Require(Plan(actor, actor with { Id = Guid.NewGuid() }).Count == 1, "duplicate credits");
Require(Plan(actor, actor with { Id = Guid.NewGuid(), Imdb = "nm9" }).Count == 0, "ambiguous TMDB");
Require(Plan(actor, actor with { Id = Guid.NewGuid(), Birth = "1963-07-03" }).Count == 0, "conflicting birth");
Require(Known(actor, peer.Id, peer.Imdb, peer.Birth) && !Known(actor, peer.Id, "nm10", peer.Birth)
    && !Known(actor, peer.Id, peer.Imdb, "1990-01-01"), "directory conflict");

var localized = SpotlightTranslation.Parse(ru, JsonSerializer.SerializeToElement(new {
    id = 500, name = peer.Name, alsoKnownAs = new[] { "Другое имя" }, imdbId = "nm0000129", birthday = actor.Birth
}), time)!;
var alias = SpotlightTranslation.Parse(en, JsonSerializer.SerializeToElement(new {
    id = 500, name = peer.Name, alsoKnownAs = new[] { "Круз", "Tom Cruise" }
}), time)!;
var absent = SpotlightTranslation.Parse(ru, JsonSerializer.SerializeToElement(new {
    id = 500, name = actor.Name, alsoKnownAs = new[] { "Tom", "Україна", "Tom Круз", "Имя\nИмя" }
}), time)!;
Require(localized.Name == peer.Name && localized.Imdb == "nm129" && alias.Name == actor.Name
    && absent.Name == null, "localized name, fallback and negative answer");
Require(SpotlightTranslation.Parse(ru, JsonSerializer.SerializeToElement(new { id = 499, name = "Круз" }), time) == null,
    "wrong person returned");
Require(SpotlightTranslation.Language("Cillian Murphy") == "en" && SpotlightTranslation.Language("Zoë Saldaña") == "en"
    && SpotlightTranslation.Language("Фёдор") == "ru", "language");
Require(localized.Matches(actor.Imdb, "1962-07-02", true) &&
    !localized.Matches(null, "1962-07-02", true) && !localized.Matches("nm42", "1962-07-02", true)
    && !localized.Matches(actor.Imdb, "1962-07-02", false) && !localized.Matches(actor.Imdb, "1962-07-01", true)
    && !localized.Matches(actor.Imdb, "1962-07-04", true), "UTC midnight exception");
var projection = new Dictionary<Guid, Identity>();
AddTranslation(projection, actor, localized with { Birth = "1980-01-01" });
AddTranslation(projection, actor, localized with { Imdb = "nm77" });
AddTranslation(projection, actor, localized with { Key = new(499, "ru") });
Require(projection.Count == 0, "wrong actor");
AddTranslation(projection, actor, localized);
Require(projection[actor.Id].original == peer.Name && projection[actor.Id].group == actor.Id.ToString("N"),
    "preserve the actor route");
Require(localized.Fresh(time + 29 * 86400) && !localized.Fresh(time + 30 * 86400)
    && localized.Usable(time + 31 * 86400) && !localized.Usable(time + 90 * 86400)
    && absent.Fresh(time + 6 * 86400) && !absent.Fresh(time + 7 * 86400), "expiry");

var file = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N") + ".db");
SqliteConnection Open()
{
    var db = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = file, Pooling = false }.ToString());
    db.Open();
    return db;
}
try
{
    var store = new SpotlightNameStore(Open);
    Require(store.Load(time).Count == 0, "empty cache");
    store.Save([absent, alias]);
    Require(new SpotlightNameStore(Open).Load(time).Contains(absent), "remember no matching language");
    store.Save([localized]);
    var restored = new SpotlightNameStore(Open).Load(time);
    Require(restored.Count == 2 && restored.Contains(localized) && restored.Contains(alias), "restart and replace");
    Require(store.Load(time + 91 * 86400).Count == 0, "eviction");
}
finally { File.Delete(file); }

using var http = new HttpClient(new Provider());
var target = ("https://seerr.example.org", Guid.NewGuid().ToString("N"));
var ok = await SpotlightTranslation.Fetch(http, target, ru, default);
Require(ok.Result?.Name == peer.Name, "Seerr response");
var limited = await SpotlightTranslation.Fetch(http, target, ru, default);
Require(limited.Result == null && limited.Pause.TotalSeconds == 180, "respect Retry-After");
var offline = await SpotlightTranslation.Fetch(http, target, ru, default);
Require(offline.Result == null, "transient failures must not become negative records");
Console.WriteLine("Spotlight names: providers, grouping, RU/EN, aliases, conflict checks, cache restart/TTL and backoff passed.");

sealed class Provider : HttpMessageHandler
{
    int calls;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken ct)
    {
        if (req.Method != HttpMethod.Get || req.RequestUri!.AbsoluteUri != "https://seerr.example.org/api/v1/person/500?language=ru"
            || !req.Headers.Contains("X-API-Key") || req.Headers.Contains("Cookie") || req.Headers.Authorization != null)
            throw new Exception("unexpected request");
        if (++calls == 1) return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            { Content = new StringContent("""{"id":500,"name":"Том Круз"}""") });
        if (calls == 2)
        {
            var response = new HttpResponseMessage(HttpStatusCode.TooManyRequests);
            response.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromMinutes(3));
            return Task.FromResult(response);
        }
        throw new HttpRequestException();
    }
}
