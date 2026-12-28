using System.Collections.Concurrent;
using System.Globalization;
using System.Threading.Channels;
using Jellyfin.Data;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Querying;
using Mediaflow.Plugin.Seerr;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Spotlight;

public sealed class SpotlightNames(PluginDatabase database, ILibraryManager library, IUserManager users,
    ILogger<SpotlightNames> log) : BackgroundService
{
    sealed record Batch(Guid Viewer, Dictionary<NameKey, SpotlightPeople.Fact> Requested);
    readonly SpotlightNameStore store = new(database.Open);
    readonly SpotlightWikidata wiki = new(database.Open);
    readonly ConcurrentDictionary<NameKey, NameResult> cache = new();
    readonly ConcurrentDictionary<Guid, byte> busy = new();
    readonly Channel<Batch> queue = Channel.CreateBounded<Batch>(4);
    readonly MemoryCache localNames = new(new MemoryCacheOptions { SizeLimit = 500_000 });
    readonly HttpClient http = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false, UseCookies = false, PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    }) { Timeout = TimeSpan.FromSeconds(12), MaxResponseContentBufferSize = 4 * 1024 * 1024 };

    static bool Enabled => MediaflowPlugin.Instance.Configuration.EnableSpotlightNames;

    // The request only sees committed rows. Do not invalidate an in-flight revision
    // when a download finishes: the next normal snapshot publishes the changed titles.
    internal Dictionary<Guid, SpotlightPeople.Identity> Apply(Guid viewer,
        Dictionary<Guid, SpotlightPeople.Fact> people, Dictionary<Guid, SpotlightPeople.Identity> groups,
        IEnumerable<SpotlightIndex.Document> titles)
    {
        if (!Enabled || people.Count == 0 || !SeerrQueueService.Configured) return groups;
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var needs = SpotlightPeople.Missing(people, groups);
        localNames.TryGetValue(viewer, out HashSet<NameKey>? known);
        Dictionary<Guid, SpotlightPeople.Identity>? projected = null;
        var requested = new Dictionary<NameKey, SpotlightPeople.Fact>();
        var alternatives = new Dictionary<Guid, HashSet<long>>();
        foreach (var (key, actor) in needs)
            if (wiki.Alternative(key, actor) != null) alternatives.TryAdd(actor.Id, []);
        if (alternatives.Count > 0)
            foreach (var title in titles)
                if (title.TmdbTitle != 0)
                    foreach (var (id, credit) in title.Credits)
                        if (credit.Actor && alternatives.TryGetValue(id, out var works)) works.Add(title.TmdbTitle);
        foreach (var (key, actor) in needs)
        {
            if (known?.Contains(key) == true) continue;
            var name = wiki.Resolve(key, actor, cache, now, alternatives.GetValueOrDefault(actor.Id));
            if (name != null) SpotlightPeople.AddTranslation(projected ??= new(groups), actor, name);
            if (wiki.Pending(key, actor) || !cache.TryGetValue(key, out var item) || item.NeedsRefresh(now, actor.Name)
                || (wiki.Alternative(key, actor) is { } alt && NeedsEvidence(alt, now)))
                requested.Add(key, actor);
        }
        if (requested.Count > 0 && busy.TryAdd(viewer, 0) && !queue.Writer.TryWrite(new(viewer, requested)))
            busy.TryRemove(viewer, out _);
        return projected ?? groups;
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        await Task.Yield();
        bool loaded = false;
        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                if (!loaded)
                {
                    foreach (var row in store.Load(DateTimeOffset.UtcNow.ToUnixTimeSeconds())) cache[row.Key] = row;
                    wiki.Restore();
                    loaded = true;
                }
                var batch = await queue.Reader.ReadAsync(stoppingToken);
                try { await Fill(batch, stoppingToken); }
                finally { busy.TryRemove(batch.Viewer, out _); }
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { break; }
            catch (Exception)
            {
                log.LogWarning("Mediaflow could not refresh Spotlight person names. Retrying later.");
                await Task.Delay(TimeSpan.FromMinutes(1), stoppingToken);
            }
        }
    }

    // Only use the directory to avoid redundant lookups. A directory-only person
    // never contributes a name, route, photo, or credit to the server's response.
    HashSet<NameKey> AlreadyAvailable(Batch batch, CancellationToken ct)
    {
        if (users.GetUserById(batch.Viewer) is not { } viewer || viewer.HasPermission(PermissionKind.IsDisabled))
            return batch.Requested.Keys.ToHashSet();
        var result = new HashSet<NameKey>();
        for (int start = 0; ; )
        {
            ct.ThrowIfCancellationRequested();
            var items = library.GetItemList(new InternalItemsQuery(viewer)
            {
                Recursive = true, IncludeItemTypes = [BaseItemKind.Person],
                EnableTotalRecordCount = false, GroupByPresentationUniqueKey = false,
                OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = start, Limit = 2048
            });
            foreach (var other in items.OfType<Person>())
            {
                if (!long.TryParse(SpotlightPeople.Provider(other, "Tmdb"), out var tmdb)
                    || SpotlightTranslation.Language(other.Name) is not { } language) continue;
                var key = new NameKey(tmdb, language);
                if (batch.Requested.TryGetValue(key, out var actor) &&
                    SpotlightPeople.Known(actor, other.Id, SpotlightPeople.Provider(other, "Imdb"),
                        other.PremiereDate?.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture))) result.Add(key);
            }
            start += items.Count;
            if (items.Count < 2048) return result;
        }
    }

    bool NeedsEvidence(NameKey key, long now) =>
        !cache.TryGetValue(key, out var details) || details.NeedsRefresh(now, requireCredits: true);

    async Task Fill(Batch batch, CancellationToken ct)
    {
        if (!Enabled || !SeerrQueueService.Configured) return;
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var known = AlreadyAvailable(batch, ct);
        if (localNames.TryGetValue(batch.Viewer, out HashSet<NameKey>? previous)) known.UnionWith(previous!);
        localNames.Set(batch.Viewer, known, new MemoryCacheEntryOptions().SetSize(1 + known.Count)
            .SetAbsoluteExpiration(TimeSpan.FromHours(6)));
        var missing = batch.Requested.Where(pair => !known.Contains(pair.Key)).ToArray();
        wiki.Warm(missing.Where(p => p.Key.Language == "ru" && p.Value.Imdb != null)
            .Select(p => p.Value.Imdb!), ct);
        var evidence = new HashSet<NameKey>();
        var keys = new HashSet<NameKey>();
        foreach (var (key, actor) in missing)
        {
            if (!cache.TryGetValue(key, out var row) || row.NeedsRefresh(now, actor.Name)) keys.Add(key);
            if (wiki.Alternative(key, actor) is { } alt && NeedsEvidence(alt, now))
            {
                evidence.Add(alt);
                keys.Add(alt);
            }
        }
        var pending = new Queue<NameKey>(keys);
        var failed = new HashSet<NameKey>();
        int empty = 0;
        while (pending.Count > 0 && Enabled && SeerrQueueService.Settings() is { } target)
        {
            var rows = new List<NameResult>(30);
            for (var i = 0; i < 10 && pending.Count > 0; i++)
            {
                ct.ThrowIfCancellationRequested();
                if (!Enabled) break;
                var page = new List<NameKey>(3);
                while (page.Count < 3 && pending.TryDequeue(out var key)) page.Add(key);
                var replies = await Task.WhenAll(page.Select(k =>
                    SpotlightTranslation.Fetch(http, target, k, ct, withCredits: evidence.Contains(k))));
                var pause = replies.Max(r => r.Pause);
                for (var j = 0; j < replies.Length; j++)
                {
                    if (replies[j].Result is { } row) rows.Add(row);
                    else if (failed.Add(page[j])) pending.Enqueue(page[j]);
                }
                empty = replies.All(r => r.Result == null) ? empty + 1 : 0;
                if (pause > TimeSpan.Zero || empty >= 3)
                {
                    Save(rows);
                    if (pause <= TimeSpan.Zero) pause = TimeSpan.FromMinutes(2);
                    await Task.Delay(pause, ct);
                    if (empty >= 3) return;
                    rows.Clear();
                    break;
                }
                await Task.Delay(500, ct);
            }
            Save(rows);
        }
    }

    void Save(List<NameResult> rows)
    {
        store.Save(rows);
        foreach (var row in rows) cache[row.Key] = row;
    }

    public override void Dispose()
    {
        base.Dispose();
        http.Dispose();
        localNames.Dispose();
    }
}
