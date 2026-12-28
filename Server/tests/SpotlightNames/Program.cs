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
string? Primary(string name) => SpotlightTranslation.Parse(ru,
    JsonSerializer.SerializeToElement(new { id = 500, name }), time)?.Name;
Require(Primary("Марвин Джонс III") == "Марвин Джонс III" && Primary("DJ Халед") == "DJ Халед" &&
    Primary("DJ Tom Круз") == null && Primary("ИмяIII") == null && Primary("DJ Smith") == null &&
    Primary("Актёр Xx") == null && Primary("Имя III\nДругое") == null, "narrow primary language exceptions");
Require(SpotlightTranslation.Parse(ru, JsonSerializer.SerializeToElement(new {
    id = 500, name = "Actor", alsoKnownAs = new[] { "DJ Халед", "Крістін", "Имя IV" }
}),time)?.Name == null, "do not weaken alias validation");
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
    var logger = Microsoft.Extensions.Logging.Abstractions.NullLogger.Instance;
    var disk = new SpotlightIndex.Store(Open, logger);
    var viewer = Guid.NewGuid();
    var film = Guid.NewGuid();
    var show = Guid.NewGuid();
    var collection = Guid.NewGuid();
    var directors = Guid.NewGuid();
    var documents = new Dictionary<Guid, SpotlightIndex.Document>();
    SpotlightIndex.Document Row(Guid id, bool box, Dictionary<Guid, SpotlightIndex.Credit> credits) =>
        new(1, id.ToString("N"), JsonSerializer.SerializeToElement(new { Id = id, Type = box ? "BoxSet" : "Movie" }),
            credits, "image", 0, box);
    documents[film] = Row(film, false, new() { [actor.Id] = new("A", "photo", true, false) });
    documents[show] = Row(show, false, new() { [actor.Id] = new("A", null, false, true),
        [directors] = new("B", "portrait", false, true) });
    documents[collection] = Row(collection, true, new());
    var feed = SpotlightIndex.SeparateFeed.Build(documents, new());
    var version = new SpotlightIndex.Version("old", new(), "split", feed.Titles, feed.Persons);
    Require(feed.Count == 5 && feed.Diff(null).Length == 5, "titles, collection and unique people");
    Require(feed.People[actor.Id].Credit is { Actor: true, Director: true, Tag: "photo" }, "one person, two roles");
    Require(feed.People[directors].Project(directors).GetProperty("Type").GetString() == "Director", "director type");
    var stored = new SpotlightIndex.Stored("scope", DateTime.UtcNow, version, documents);
    disk.Save(viewer, stored, default);
    disk = new SpotlightIndex.Store(Open, logger);
    var boot = disk.Load(viewer, "scope")!;
    Require(boot.Titles[collection].Collection && boot.Titles[film].Poster == "image", "cold restore");
    var again = SpotlightIndex.SeparateFeed.Build(boot.Titles, new());
    Require(again.Diff(boot.Current).Length == 0 && disk.Load(Guid.NewGuid(), "scope") == null, "restart and user isolation");
    var translated = SpotlightIndex.SeparateFeed.Build(boot.Titles, projection);
    Require(translated.Diff(boot.Current) is [{ Person: true, Removed: false } patch] && patch.Id == actor.Id,
        "an alias does not resend either title");
    boot.Titles.Remove(show);
    var less = SpotlightIndex.SeparateFeed.Build(boot.Titles, new());
    var diff = less.Diff(boot.Current);
    Require(diff.Length == 3 && diff.Contains(new SpotlightIndex.Delta(show, false, true))
        && diff.Contains(new SpotlightIndex.Delta(directors, true, true))
        && diff.Contains(new SpotlightIndex.Delta(actor.Id, true, false)), "lose role and remove inaccessible director");
    Require(disk.Load(viewer, "other") == null && disk.Load(viewer, "scope") == null, "discard old permission scope");
    Console.WriteLine("Spotlight: independent changes, director/actor credits, collections, restart and permission changes passed.");

    var store = new SpotlightNameStore(Open);
    using (var db = Open())
    using (var cmd = db.CreateCommand())
    {
        cmd.CommandText = """
            CREATE TABLE spotlight_person_names(tmdb INTEGER, lang TEXT, name TEXT, imdb TEXT, birth TEXT,
                checked_at INTEGER, PRIMARY KEY(tmdb,lang)) WITHOUT ROWID;
            INSERT INTO spotlight_person_names VALUES(500,'ru',NULL,'nm129','1962-07-03',2000000000);
            """;
        cmd.ExecuteNonQuery();
    }
    var old = store.Load(time).Single();
    Require(old.LegacyParser && old.NeedsRefresh(time, "Actor III") &&
        !old.NeedsRefresh(time, "Tom Cruise"), "upgrade only rechecks old mixed-name misses");
    store.Save([absent, alias]);
    Require(new SpotlightNameStore(Open).Load(time).Contains(absent), "remember no matching language");
    store.Save([localized]);
    var restored = new SpotlightNameStore(Open).Load(time);
    Require(restored.Count == 2 && restored.Contains(localized) && restored.Contains(alias), "restart and replace");
    var wiki = new SpotlightWikidata(Open);
    wiki.Restore();
    wiki.Warm(["nm129", "nm262635", "nm0"], default);
    wiki = new SpotlightWikidata(Open);
    wiki.Restore();
    Require(wiki.Find("nm129") is { Tmdb: 500, Birth: "1962-07-03", Name: "Том Круз" } &&
        !wiki.Pending(ru, actor with { Imdb = "nm0" }) && wiki.Find("nm0") == null, "Wikidata positive/negative restart");
    var answers = new Dictionary<NameKey, NameResult> { [ru] = localized with { Name = null } };
    Require(wiki.Resolve(ru, actor, answers, time)?.Name == peer.Name, "Wikidata fallback");
    Require(wiki.Resolve(ru, actor, answers, time + 90 * 86400) == null &&
        wiki.Resolve(ru, actor with { Birth = "1963-07-03" }, answers, time) == null &&
        wiki.Resolve(ru, actor with { Imdb = null }, answers, time) == null, "expired or conflicting fallback");
    answers[ru] = absent;
    Require(wiki.Resolve(ru, actor, answers, time) == null, "Seerr IMDb confirmation required");
    answers[ru] = localized with { Name = "Другое имя" };
    Require(wiki.Resolve(ru, actor, answers, time)?.Name == "Другое имя", "prefer TMDB");
    var original = new NameKey(1212362, "ru");
    var wrong = new Fact(Guid.NewGuid(), "Chris Evans", null, "1212362", "nm262635", "1981-06-12", true);
    var candidate = new NameKey(16828, "ru");
    Require(wiki.Alternative(original, wrong) == candidate &&
        wiki.Alternative(original, wrong with { Birth = null }) == null, "require dated, unique mapping");
    var proof = new NameResult(candidate, "Крис Эванс", "nm262635", "1981-06-13", time) { Credits = [44] };
    store.Save([proof]);
    answers[candidate] = store.Load(time).Single(v => v.Key == candidate);
    answers[original] = new(original, "Крис Эванс", "nm262632", "1966-04-01", time);
    var fixedName = wiki.Resolve(original, wrong, answers, time, new HashSet<long> { 44 });
    Require(fixedName != null && fixedName.Name == proof.Name && fixedName.Key == original && answers[original].Imdb == "nm262632",
        "borrow spelling only, no pollution of the primary key");
    Require(wiki.Resolve(original, wrong, answers, time, new HashSet<long> { -44 }) == null &&
        wiki.Resolve(original, wrong, answers, time, new HashSet<long>()) == null, "verify profile and media kind");
    answers[candidate] = proof with { Birth = "1966-04-01" };
    Require(wiki.Resolve(original, wrong, answers, time, new HashSet<long> { 44 }) == null, "alternate birth conflict");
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
using var filmography = new HttpClient(new CreditsProvider());
var verified = await SpotlightTranslation.Fetch(filmography, target, ru, default, withCredits: true);
Require(verified.Result?.Credits?.SequenceEqual(new long[] { -5, 6 }) == true, "cast only, not crew");
Require(SpotlightWikidata.Cast(JsonSerializer.SerializeToElement(new { id = 501, cast = new int[] { } }), 500) == null,
    "wrong person filmography");
Console.WriteLine("Spotlight: offline Wikidata, RU markers, identity, credit proof, cold/warm caches and migration passed.");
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

sealed class CreditsProvider : HttpMessageHandler
{
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken ct)
    {
        if (!req.Headers.Contains("X-API-Key")) throw new Exception("missing Seerr access");
        var json = req.RequestUri!.PathAndQuery switch
        {
            "/api/v1/person/500?language=ru" => """{"id":500,"name":"Том Круз","imdbId":"nm0000129","birthday":"1962-07-03"}""",
            "/api/v1/person/500/combined_credits?language=ru" =>
                """{"id":500,"cast":[{"mediaType":"tv","id":5},{"mediaType":"movie","id":6}],"crew":[{"id":7}]}""",
            _ => throw new Exception("unexpected request")
        };
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(json) });
    }
}
