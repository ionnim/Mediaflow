using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Mediaflow.Plugin.Seerr;
using Microsoft.Data.Sqlite;

static void Check(bool success, string scenario)
{
    if (!success) throw new Exception(scenario);
    Console.WriteLine("OK " + scenario);
}
static async Task Reject<T>(Func<Task> run, string label) where T : Exception
{
    try { await run(); }
    catch (T) { Check(true, label); return; }
    throw new Exception(label);
}
static QueueSelection Tv(int id, params int[] seasons) => new("tv", id, seasons.Length == 0 ? [1] : seasons);
static QueueSelection Movie(int id) => new("movie", id);

// Exercise the real key ring in a disposable directory. Never use a developer's service credentials.
var keyRoot = Directory.CreateTempSubdirectory("mediaflow-keys-");
const string keyFile = "MEDIAFLOW_SEERR_API_KEY_FILE", keyVariable = "MEDIAFLOW_SEERR_API_KEY";
Environment.SetEnvironmentVariable(keyFile, null);
Environment.SetEnvironmentVariable(keyVariable, null);
try
{
    const string firstUrl = "https://seerr.example.invalid/base", secondUrl = "https://seerr.example.invalid/other";
    var keys = new SeerrKeys(keyRoot.FullName);
    Check(keys.Read(firstUrl, null) == null && keys.Status(firstUrl, null) == "none", "legacy address without key");
    var secret = Guid.NewGuid().ToString();
    var replacement = Guid.NewGuid().ToString();
    var service = Guid.NewGuid().ToString();
    var path = Path.Combine(keyRoot.FullName, "service.txt");
    Environment.SetEnvironmentVariable(keyVariable, service);
    Check(keys.Read(firstUrl, null) == service && keys.Status(firstUrl, null) == "service", "legacy service environment");
    Environment.SetEnvironmentVariable(keyFile, path);
    Check(keys.Read(firstUrl, null) == null && keys.Status(firstUrl, null) == "serviceUnavailable", "unreadable file does not fall back");
    File.WriteAllText(path, replacement + Environment.NewLine);
    Check(keys.Read(firstUrl, null) == replacement, "service file before environment");
    var saved = keys.Update(null, null, firstUrl, " " + secret + " ", false);
    Check(saved != null && !saved.Contains(secret) && keys.Read(firstUrl, saved) == secret &&
        keys.Status(firstUrl, saved) == "saved", "dashboard override protected");
    Check(keys.Update(firstUrl, saved, firstUrl, "", false) == saved, "blank field preserves saved key");
    var reopened = new SeerrKeys(keyRoot.FullName);
    Check(reopened.Read(firstUrl, saved) == secret, "saved key survives restart");
    Check(reopened.Read(secondUrl, saved) == null && reopened.Status(secondUrl, saved) == "unreadable",
        "key bound to exact address including prefix");
    Check(reopened.Read(firstUrl, "broken") == null, "unreadable protected value does not fall back");
    await Reject<ArgumentException>(() => Task.FromResult(keys.Update(firstUrl, saved, secondUrl, null, false)),
        "address change requires key replacement or removal");
    await Reject<ArgumentException>(() => Task.FromResult(keys.Update(null, null, null, secret, false)),
        "key requires an address");
    await Reject<ArgumentException>(() => Task.FromResult(keys.Update(null, null, firstUrl, "a\nb", false)),
        "invalid key rejected");
    var changedKey = reopened.Update(firstUrl, saved, secondUrl, replacement, false);
    Check(changedKey != saved && reopened.Read(secondUrl, changedKey) == replacement, "replace address and key together");
    var removedKey = reopened.Update(secondUrl, changedKey, secondUrl, null, true);
    Check(removedKey == null && reopened.Status(secondUrl, removedKey) == "service", "removing key restores service configuration");
}
finally
{
    Environment.SetEnvironmentVariable(keyFile, null);
    Environment.SetEnvironmentVariable(keyVariable, null);
    keyRoot.Delete(true);
}

using var db = new Fixture();
var viewer = db.Api.Viewer;
var seerr = db.Api;
var initial = await db.Read();
var add = new QueueCommand(Guid.NewGuid(), initial.Binding, 0, "add", Enumerable.Range(1, 5).Select(n => Tv(n)).ToArray());
var first = await db.Apply(add);
Check(first.Entries.Select(e => e.MediaId).SequenceEqual([3,4,5]) && seerr.Posts.SequenceEqual([1,2]), "two of five");
Check(first.Events.All(e => e.Status == 1 && e.RequestId > 0) && first.SentVersion == 2, "pending and real request IDs");
await db.Apply(add);
await db.Read();
Check(seerr.Posts.Count == 2, "command replay and read do not send");
var move = new QueueCommand(Guid.NewGuid(), first.Binding, first.Version, "move", ItemId: first.Entries.Last().Id, Position: 1);
var moved = await db.Apply(move);
await Reject<QueueConflict>(() => db.Apply(move with { CommandId = Guid.NewGuid() }), "stale order rejected");
await Reject<QueueProblem>(() => db.Engine.Read(viewer, 21, default), "profile mismatch");
await Reject<QueueProblem>(() => db.Engine.Apply(Guid.NewGuid(), 20, move, default), "foreign mutation");
await Reject<QueueProblem>(() => db.Engine.Read(Guid.NewGuid(), 20, default), "foreign read");
seerr.TvSlots = 1;
db.Restart();
await db.Tick();
var resumed = await db.Read();
Check(seerr.Posts.SequenceEqual([1,2,5]) && resumed.Entries.Select(e => e.MediaId).SequenceEqual([3,4]), "restart sends promoted fifth");
seerr.Status = 2;
var mixed = await db.Add(Movie(11), Movie(12), Movie(13));
Check(seerr.Posts.Last() == 11 && mixed.Entries.Count(e => e.MediaType == "movie") == 2 && mixed.Events[0].Status == 2, "independent movie quota and approval");
var removed = await db.Apply(new(Guid.NewGuid(), mixed.Binding, mixed.Version, "remove", ItemId: mixed.Entries.Last().Id));
Check(removed.Entries.All(e => e.MediaId != 13) && seerr.Posts.Count == 4, "remove only waiting movie");
seerr.Available.Add(3);
seerr.Foreign.Add((4,1));
seerr.MovieSlots = 1;
await db.Tick();
var skipped = await db.Read();
Check(skipped.Entries.Length == 0 && skipped.Events.Any(e => e.MediaId == 4 && e.RequestId == null && e.Reason == "requested") &&
    skipped.Events.Any(e => e.MediaId == 3 && e.Reason == "available") && seerr.Posts.Last() == 12, "availability and anonymous overlap skipped");
seerr.TvSlots = 2;
seerr.Foreign.Add((21,2));
var seasons = await db.Add(Tv(21,4,2,1,3,4));
Check(seerr.Seasons.TakeLast(2).SequenceEqual([1,3]) && seasons.Entries.Single().Seasons!.Single() == 4, "seasons sorted, duplicate and foreign season removed");
seerr.TvLimit = 0;
await db.Tick();
Check((await db.Read()).Entries.Length == 0, "unlimited is not zero");
seerr.Partial = false;
seerr.TvSlots = seerr.TvLimit = 2;
await Reject<QueueProblem>(() => db.Add(Tv(22,1)), "full set required");
var full = await db.Add(Tv(22,1,2,3,4));
Check(full.Entries.Single().Reason == "tooLarge", "impossible group leaves active order");
seerr.TvLimit = 4;
var waiting = await db.Add(Tv(23,1,2,3,4));
Check(waiting.Entries.Last().Seasons!.Length == 4, "whole set waiting");
seerr.TvSlots = 4;
await db.Tick();
Check(seerr.Posts.Last() == 23 && seerr.TvSlots == 0, "whole set posts once");
seerr.MovieSlots = 1;
seerr.Mode = "timeout";
await db.Add(Movie(31));
db.Restart();
await db.Tick();
Check(seerr.Posts.Count(x => x == 31) == 1 && (await db.Read()).Entries.All(x => x.MediaId != 31), "response lost after acceptance, reconciled once");
foreach (var code in new[] { "202", "409", "noId" })
{
    seerr.Mode = code;
    seerr.MovieSlots = 1;
    var result = await db.Add(Movie(40 + seerr.Posts.Count));
    Check(result.Entries.All(x => x.MediaType != "movie"), "reconcile " + code);
}
seerr.MovieSlots = 1;
seerr.Mode = "ambiguous";
await db.Add(Movie(70));
var locked = await db.Read();
await Reject<QueueConflict>(() => db.Apply(new(Guid.NewGuid(), locked.Binding, locked.Version, "remove",
    ItemId: locked.Entries.Last().Id)), "uncertain item locked");
for (int i = 0; i < 4; i++) await db.Tick(600);
Check(seerr.Posts.Count(x => x == 70) == 1 && (await db.Read()).Entries.Last().State == "attention", "no blind resend");
seerr.Mode = "throttle";
await db.Add(Movie(71));
await db.Tick();
Check(seerr.Posts.Count(x => x == 71) == 1, "Retry-After respected");
await db.Tick(240);
Check(seerr.Posts.Count(x => x == 71) == 2, "rate-limited operation resumes");
seerr.Permissions = 0;
await Reject<QueueProblem>(() => db.Add(Movie(72)), "no permission");
seerr.Permissions = 32;
seerr.MovieSlots = 0;
await db.Add(Movie(73));
seerr.MovieSlots = 1;
seerr.Installation = "other";
await db.Tick();
Check(!seerr.Posts.Contains(73) && (await db.Read()).Entries.Length == 0, "new installation cannot inherit old queue");
seerr.WrongUser = true;
await Reject<QueueProblem>(() => db.Read(), "auth/me mismatch");
seerr.WrongUser = false;
seerr.Disabled = true;
await Reject<QueueProblem>(() => db.Read(), "disabled");
db.Enabled = false;
await Reject<QueueProblem>(() => db.Read(), "secret or Jellyfin user unavailable");
using var busy = new Fixture();
busy.Api.Mode = "pause";
var running = busy.Add(Movie(85));
await busy.Api.Entered.Task.WaitAsync(TimeSpan.FromSeconds(4));
var inFlight = await busy.Read();
Check(inFlight.Entries.Single().State == "sending", "durable claim visible to a second device");
foreach (var action in new[] {"move", "remove", "add"})
{
    await Reject<QueueConflict>(() => busy.Apply(new(Guid.NewGuid(), inFlight.Binding, inFlight.Version,
        action, [Movie(85)], inFlight.Entries[0].Id, 1)), "busy " + action);
}
busy.Api.Resume.SetResult();
await running;
Check(busy.Api.Posts.Count == 1, "one concurrent POST");
foreach (var failure in new[] { "quota", "blocked", "permission" })
{
    using var record = new Fixture();
    record.Api.Mode = failure;
    var state = await record.Add(Movie(87));
    Check(state.Entries.Single().Reason == failure && (failure == "quota") == (state.Entries.Single().State == "waiting"),
        "HTTP 403 " + failure);
}
using var filtered = new Fixture();
filtered.Api.MovieSlots = 0;
await filtered.Add(Movie(101));
await filtered.Add(Movie(101));
Check((await filtered.Read()).Entries.Length == 1, "different commands deduplicate an active title");
filtered.Api.MovieSlots = 1;
filtered.Api.Permissions = 0;
await filtered.Tick();
Check(filtered.Api.Posts.Count == 0 && (await filtered.Read()).Entries.Single().Reason == "permission", "revoked while waiting");
using var changed = new Fixture();
changed.Api.MovieSlots = 0;
await changed.Add(Movie(102));
changed.Api.MovieSlots = 1;
changed.Api.HostMismatch = true;
await changed.Tick();
Check(changed.Api.Posts.Count == 0, "different Jellyfin installation");
using var missing = new Fixture();
missing.Api.NoQuota = true;
var unknown = await missing.Add(Movie(103));
Check(missing.Api.Posts.Count == 0 && unknown.Quota?.Movie == null, "missing quota never implies unlimited");
missing.Api.NoQuota = false;
await missing.Tick();
Check(missing.Api.Posts.Count == 1, "recovered quota");
using var defaults = new Fixture();
defaults.Api.DefaultQuotas = true;
var unlimited = await defaults.Add(Movie(133), Movie(134), Tv(135, 1, 2));
Check(unlimited.Quota?.Movie?.Limit == 0 && unlimited.Quota.Tv?.Limit == 0 &&
    unlimited.Entries.Length == 0 && defaults.Api.Posts.Count == 4, "unset Seerr quotas omit limit and remaining");
Check(QueueLimit.Parse(JsonSerializer.SerializeToElement(new { restricted = false })) == null &&
    QueueLimit.Parse(JsonSerializer.SerializeToElement(new { limit = 0, restricted = true })) == null,
    "incomplete or contradictory quota stays unknown");
using var dates = new Fixture();
dates.Api.Future = true;
var preorder = await dates.Add(Movie(104), Tv(105), Tv(106, 2), Movie(107), Tv(108, 3));
Check(dates.Api.Posts.SequenceEqual([105, 106, 104]), "unreleased movie and seasons can be submitted");
Check(preorder.Entries.Select(e => e.MediaId).SequenceEqual([107, 108]), "preorders still respect separate quotas");
Check(preorder.Quota?.Movie?.Used == 1 && preorder.Quota.Tv?.Used == 2, "quota usage for the client forecast");
dates.Restart();
dates.Api.MovieSlots = dates.Api.TvSlots = 1;
await dates.Tick();
Check(dates.Api.Posts.SequenceEqual([105, 106, 104, 108, 107]), "drain preorders without waiting for a release");
Check(dates.Api.SeasonLookups == 0, "queue does not require episode schedules");
await Reject<QueueProblem>(() => dates.Add(Tv(105, 9)), "nonexistent season remains invalid");
using var releases = new Fixture();
releases.Api.DefaultQuotas = true;
releases.Api.ReleaseRecords = [];
var undated = await releases.Add(Movie(140), Movie(141), Tv(142));
Check(undated.Entries.Length == 0 && undated.Events.All(e => e.Reason == "sent") &&
    releases.Api.Posts.Count == 3, "missing release metadata is not a rejection");
releases.Api.ReleaseRecords = new object[] {
    new { release_dates = new[] { new { type = 3, release_date = "2024-01-01" } } },
    new { release_dates = new[] { new { type = 4, release_date = "2030-01-01T00:00:00.000Z" } } }
};
var mixedDates = await releases.Add(Movie(143), Tv(144, 9));
Check(releases.Api.Posts.Last() == 143 && mixedDates.Events.Any(e =>
    e.MediaId == 144 && e.Reason == "season" && e.Name == "Show"), "batch accepts future titles and explains invalid seasons");
releases.Api.ReleaseRecords = new object[] { new { release_dates = new[] { new { type = 5, release_date = "unknown" } } } };
await releases.Add(Movie(146));
Check(releases.Api.Posts.Last() == 146, "unconfirmed release does not block requests");
using var local = new Fixture();
local.Local.Add(112);
var visible = await local.Add(Movie(112), Movie(113));
Check(local.Api.Posts.SequenceEqual([113]) && visible.Events.Any(e => e.MediaId == 112 && e.Reason == "available"),
    "visible Jellyfin match consumes no quota");
using var denial = new Fixture();
denial.Api.MovieSlots = 0;
await denial.Add(Movie(120));
denial.Api.Mode = "declined";
denial.Api.MovieSlots = 1;
await denial.Tick();
await denial.Tick();
Check(!denial.Api.Posts.Contains(120) && (await denial.Read()).Entries.Length == 0, "web decline stops queue");
using var choices = new Fixture();
var selected = Movie(125) with { ServerId = 0, ProfileId = 5, Tags = [8] };
await choices.Add(selected);
Check(choices.Api.Posts.SequenceEqual([125]) && !choices.Api.LastPost.TryGetProperty("profileId", out _),
    "viewer keeps server and tags, leaving quality to Seerr");
await Reject<QueueProblem>(() => choices.Add(Movie(126) with { RootFolder = "other" }), "viewer cannot override root");
await Reject<QueueProblem>(() => choices.Add(Movie(127) with { Tags = [91] }), "invalid tags rejected");
choices.Api.Permissions = 32 | 16;
await choices.Add(Tv(128) with { ProfileId = 5 });
Check(choices.Api.Posts.Last() == 128 && !choices.Api.LastPost.TryGetProperty("profileId", out _),
    "request managers without admin rights cannot choose TV quality");
using var quality = new Fixture();
quality.Api.Permissions = 2;
await quality.Add(selected);
Check(quality.Api.LastPost.Number("profileId") == 5, "admin can choose a valid profile");
await Reject<QueueProblem>(() => quality.Add(Movie(129) with { ProfileId = 91 }), "unknown admin profile rejected");
await quality.Add(Movie(130) with { ProfileId = 5 });
quality.Api.Permissions = 32;
quality.Api.MovieSlots = 1;
quality.Restart();
await quality.Tick();
Check(quality.Api.Posts.SequenceEqual([125, 130]) && !quality.Api.LastPost.TryGetProperty("profileId", out _),
    "a queued override does not survive loss of admin rights");
Console.WriteLine("Queue scenarios passed");

sealed class Clock : TimeProvider
{
    public DateTimeOffset Now = DateTimeOffset.Parse("2026-01-05T00:00:00Z");
    public override DateTimeOffset GetUtcNow() => Now;
}

sealed class Fixture : IDisposable
{
    public readonly FakeSeerr Api = new();
    readonly Clock clock = new();
    readonly string file = Path.GetTempFileName();
    public bool Enabled = true;
    public HashSet<int> Local = [];
    public QueueEngine Engine = null!;
    readonly HttpClient http;
    public Fixture() { http = new(Api); Restart(); }
    public void Restart()
    {
        var store = new QueueStore(() =>
        {
            var c = new SqliteConnection($"Data Source={file};Pooling=False");
            c.Open();
            return c;
        });
        Engine = new QueueEngine(store, _ => Enabled ? new QueueApi(http,
            new("https://queue.invalid/base", Api.TestKey, Api.Host), clock) : null, clock, (_, selection) => Local.Contains(selection.MediaId) ? 1 : 0);
    }
    public Task<QueueSnapshot> Read() => Engine.Read(Api.Viewer, 20, default);
    public Task<QueueSnapshot> Apply(QueueCommand command) => Engine.Apply(Api.Viewer, 20, command, default);
    public async Task<QueueSnapshot> Add(params QueueSelection[] selections)
    {
        var state = await Read();
        return await Apply(new(Guid.NewGuid(), state.Binding, state.Version, "add", selections));
    }
    public Task Tick(int seconds = 70) { clock.Now = clock.Now.AddSeconds(seconds); return Engine.RunDue(default); }
    public void Dispose() { http.Dispose(); File.Delete(file); }
}

sealed class FakeSeerr : HttpMessageHandler
{
    public Guid Viewer = Guid.NewGuid(), Host = Guid.NewGuid();
    public string Installation = "first", Mode = "", TestKey = Guid.NewGuid().ToString();
    public int MovieSlots = 1, TvSlots = 2, TvLimit = 2, Permissions = 32, Status = 1;
    public bool Partial = true, WrongUser, Disabled, HostMismatch, NoQuota, DefaultQuotas, Future;
    public object[]? ReleaseRecords;
    public int SeasonLookups;
    public TaskCompletionSource Entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource Resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public List<int> Posts = [], Seasons = [];
    public JsonElement LastPost;
    public HashSet<int> Available = [];
    public HashSet<(int,int)> Foreign = [];
    readonly List<(int Media, object Request)> accepted = [];
    static HttpResponseMessage Reply(object data, int code = 200) =>
        new((HttpStatusCode)code) { Content = JsonContent.Create(data) };
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken token)
    {
        var path = req.RequestUri!.AbsolutePath.Replace("/base/api/v1/", "");
        if (path == "settings/public") return Reply(new { plexClientIdentifier = Installation, partialRequestsEnabled = Partial });
        if (req.Headers.GetValues("X-API-Key").Single() != TestKey) throw new Exception("key");
        if (path == "settings/jellyfin") return Reply(new { serverId = HostMismatch ? Guid.NewGuid() : Host });
        if (!path.StartsWith("user/jellyfin/") && req.Headers.GetValues("X-API-User").Single() != "20")
            throw new Exception("admin context");
        if (path.StartsWith("user/jellyfin/") || path == "auth/me")
            return Reply(new { id = WrongUser && path == "auth/me" ? 1 : 20, jellyfinUserId = Viewer,
                permissions = Permissions, disabled = Disabled, createdAt = "2024-01-01" });
        if (path == "user/20/quota" && NoQuota) return Reply(new { });
        if (path == "user/20/quota" && DefaultQuotas) return Reply(new
        {
            movie = new { used = 0, restricted = false },
            tv = new { used = 0, restricted = false, days = 7 }
        });
        if (path == "user/20/quota") return Reply(new
        {
            movie = new { limit = 1, remaining = MovieSlots, days = 9, used = 1 - MovieSlots },
            tv = new { limit = TvLimit, remaining = TvSlots, days = 3, used = TvLimit - TvSlots }
        });
        if (path == "service/radarr") return Reply(new[] { new { id = 0, isDefault = true, is4k = false } });
        if (path == "service/radarr/0") return Reply(new { server = new { id = 0 }, profiles = new[] { new { id = 5 } }, tags = new[] { new { id = 8 } } });
        if (path == "request")
        {
            var r = await req.Content!.ReadFromJsonAsync<JsonElement>(token);
            foreach (var key in new[] { "userId", "ignoreQuota", "is4k", "rootFolder" })
                if (r.TryGetProperty(key, out _)) throw new Exception("unexpected override");
            int id = r.GetProperty("mediaId").GetInt32();
            if (id == 125 && (r.Number("serverId") != 0 || r.Field("tags")[0].GetInt32() != 8))
                throw new Exception("routing");
            LastPost = r;
            Posts.Add(id);
            var mode = Mode;
            Mode = "";
            if (mode == "pause") { Entered.SetResult(); await Resume.Task; }
            if (mode is "quota" or "blocked" or "permission") return Reply(new { message = mode }, 403);
            if (mode == "ambiguous") throw new HttpRequestException();
            if (mode == "throttle")
            {
                var response = Reply(new { }, 429);
                response.Headers.RetryAfter = new(TimeSpan.FromSeconds(240));
                return response;
            }
            int[] seasons = r.TryGetProperty("seasons", out var s) ? s.EnumerateArray().Select(e => e.GetInt32()).ToArray() : [];
            Seasons.AddRange(seasons);
            if (!DefaultQuotas)
            {
                if (seasons.Length == 0) MovieSlots--;
                else if (TvLimit > 0) TvSlots -= seasons.Length;
            }
            if (MovieSlots < 0 || TvSlots < 0) throw new Exception("over quota");
            var request = new { id = Posts.Count, media = new { tmdbId = id }, status = Status,
                requestedBy = new { id = 20 }, seasons = seasons.Select(n => new { seasonNumber = n }) };
            accepted.Add((id, request));
            if (mode == "timeout") throw new HttpRequestException();
            return mode switch { "noId" => Reply(new { }, 201), "202" => Reply(new { }, 202),
                "409" => Reply(new { }, 409), _ => Reply(request, 201) };
        }
        var components = path.Split('/');
        int media = int.Parse(components[1]);
        if (components.Length == 4) SeasonLookups++;
        if (components.Length == 4) return Reply(new { seasonNumber = int.Parse(components[3]),
            episodes = new[] { new { episodeNumber = 1, airDate = Future ? "2030-01-01" : "2025-01-01" } } });
        var requests = accepted.Where(x => x.Media == media).Select(x => x.Request).ToList();
        if (Mode == "declined") requests.Add(new { id = 901, requestedBy = new { id = 20 }, status = 3 });
        foreach (var (id, season) in Foreign.Where(x => x.Item1 == media))
            requests.Add(new { id = 900, requestedBy = new { id = 99 }, status = 1, seasons = new[] { new { seasonNumber = season } } });
        return Reply(new { id = media, name = "Show", title = "Movie",
            mediaInfo = new { status = Available.Contains(media) ? 5 : 1, requests },
            seasons = Enumerable.Range(1,4).Select(n => new { seasonNumber = n }),
            releases = new { results = ReleaseRecords ?? new object[] { new { releaseDates = new[] { new { type = 4, releaseDate = Future ? "2030-01-01" : "2025-01-01" } } } } } });
    }
}
