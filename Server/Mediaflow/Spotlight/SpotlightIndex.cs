using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Dto;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.Querying;
using Microsoft.Extensions.Caching.Memory;
using Viewer = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Spotlight;

// Independent of the recommender, its scan and its optional model. Only active viewers
// occupy memory. Eviction or a server restart is recoverable with a full first page.
public sealed class SpotlightIndex : IDisposable
{
    internal sealed record Document(long Stamp, string Hash, JsonElement Data, Dictionary<Guid, string?> Credits,
        string? Poster, long TmdbTitle);
    internal sealed record Picture(Guid Title, string Tag);
    internal sealed record Version(string Revision, Dictionary<Guid, string> Hashes);
    internal sealed record Snapshot(string Scope, long Generation, DateTime Checked, DateTime Rebuilt,
        Version Current, Version[] Previous, Dictionary<Guid, Document> Titles, Dictionary<Guid, Picture> Pictures,
        Dictionary<Guid, SpotlightPeople.Fact> People, Dictionary<Guid, SpotlightPeople.Identity> BaseGroups,
        Dictionary<Guid, SpotlightPeople.Identity> Groups)
    {
        // Keys come only from the four retained versions or the initial full download.
        // Pagination does not repeatedly diff and allocate the entire library.
        internal ConcurrentDictionary<string, Change[]> Pages { get; } = new();

        // Never cache a request, a permission decision or an arbitrary lookup key.
        // The only entries are provider IDs already in this viewer's immutable revision.
        private readonly Lazy<ILookup<(string Kind, string Provider, string Value), Guid>> _providers =
            new(() => ProviderKeys(Titles).ToLookup(pair => pair.Key, pair => pair.Id));

        private static IEnumerable<((string, string, string) Key, Guid Id)> ProviderKeys(Dictionary<Guid, Document> titles)
        {
            foreach (var (id, row) in titles)
            {
                if (!row.Data.TryGetProperty("ProviderIds", out var ids) || ids.ValueKind != JsonValueKind.Object)
                    continue;
                var kind = row.Data.GetProperty("Type").GetString();
                if (kind is not ("Movie" or "Series")) continue;
                foreach (var prop in ids.EnumerateObject())
                {
                    var key = prop.Name.ToLowerInvariant();
                    if (key is ("tmdb" or "imdb" or "tvdb") && prop.Value.ValueKind == JsonValueKind.String
                        && prop.Value.GetString() is { Length: > 0 and <= 19 } value)
                    {
                        if (key != "imdb" && long.TryParse(value, out var number) && number > 0)
                            value = number.ToString(System.Globalization.CultureInfo.InvariantCulture);
                        yield return ((kind, key, value.ToLowerInvariant()), id);
                    }
                }
            }
        }

        internal IEnumerable<Guid> Candidates(string kind, string provider, string value) =>
            _providers.Value[(kind, provider, value)];

        // Project only affected rows on the requested page. The raw DTOs stay
        // immutable and usable by older clients and by later revisions.
        internal JsonElement Project(Document row)
        {
            if (Groups.Count == 0 || !row.Credits.Keys.Any(Groups.ContainsKey)) return row.Data;
            var data = JsonNode.Parse(row.Data.GetRawText())!;
            foreach (var actor in data["People"]!.AsArray())
                if (Groups.TryGetValue(Guid.ParseExact(actor!["Id"]!.GetValue<string>(), "N"), out var identity))
                    actor["SpotlightIdentity"] = JsonSerializer.SerializeToNode(identity);
            return JsonSerializer.SerializeToElement(data);
        }
    }
    internal readonly record struct Change(Guid Id, Document? Row);

    private readonly ILibraryManager _library;
    private readonly IUserManager _users;
    private readonly ViewerAccess _access;
    private readonly SpotlightNames _names;
    // Keep at most a few recently used libraries, weighted by titles and cast size.
    private readonly MemoryCache _cache = new(new MemoryCacheOptions { SizeLimit = 1_500_000 });
    private readonly SemaphoreSlim _scan = new(1, 1);
    internal readonly SemaphoreSlim ImageSlots = new(2, 2);
    private readonly object _events = new();
    private readonly Dictionary<Guid, long> _changes = new();
    private long _reset, _generation;

    public SpotlightIndex(ILibraryManager library, IUserManager users, ViewerAccess access, SpotlightNames names)
    {
        _library = library;
        _users = users;
        _access = access;
        _names = names;
        library.ItemAdded += Changed;
        library.ItemUpdated += Changed;
        library.ItemRemoved += Changed;
    }

    private void Changed(object? sender, ItemChangeEventArgs e)
    {
        if (e.Item is not (Movie or Folder or Person)) return;
        lock (_events)
        {
            _changes[e.Item.Id] = ++_generation;
            if (_changes.Count > 8192)
            {
                _changes.Clear();
                _reset = _generation;
            }
        }
    }

    private static string Hash<T>(T value) => Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(value)));

    private string Scope(Viewer user, List<BaseItem> roots) => Hash(new {
        user.Id, _users.GetUserDto(user).Policy,
        Roots = roots.OrderBy(x => x.Id).Select(x => new { x.Id, x.PhysicalLocations })
    });

    internal bool IsCurrent(Viewer user, Snapshot snapshot) =>
        snapshot.Generation == Volatile.Read(ref _generation) && Scope(user, _access.AvailableRoots(user)) == snapshot.Scope;

    internal Snapshot? Current(Viewer user, string revision) =>
        _cache.TryGetValue(user.Id, out Snapshot? value) && value != null
        && value.Current.Revision == revision && IsCurrent(user, value) ? value : null;

    // Pages after the first always use a pinned, immutable revision. Never concatenate
    // a response assembled before a library or policy change with one assembled after.
    internal async Task<Snapshot?> Read(Viewer user, IDtoService dtos, CancellationToken token)
    {
        await _scan.WaitAsync(token);
        try
        {
            var roots = _access.AvailableRoots(user);
            var scope = Scope(user, roots);
            _cache.TryGetValue(user.Id, out Snapshot? prior);
            if (prior?.Scope != scope) prior = null;
            var now = DateTime.UtcNow;
            long generation, reset;
            HashSet<Guid> changed;
            lock (_events)
            {
                generation = _generation;
                reset = _reset;
                if (prior?.Generation == generation && now - prior.Checked < TimeSpan.FromMinutes(5)) return prior;
                changed = _changes.Where(e => e.Value > (prior?.Generation ?? generation)).Select(e => e.Key).ToHashSet();
            }

            var rebuild = prior == null || prior.Generation < reset || now - prior.Rebuilt >= TimeSpan.FromHours(1);
            var titles = new Dictionary<Guid, Document>();
            var options = new DtoOptions(false) {
                Fields = [ItemFields.OriginalTitle, ItemFields.ProviderIds, ItemFields.Genres, ItemFields.People, ItemFields.SortName],
                EnableImages = true, ImageTypes = [ImageType.Primary], ImageTypeLimit = 1, EnableUserData = false
            };
            for (var start = 0; roots.Count > 0;)
            {
                token.ThrowIfCancellationRequested();
                var batch = _library.GetItemList(new InternalItemsQuery(user) {
                    Recursive = true, IsVirtualItem = false, IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Series],
                    EnableTotalRecordCount = false, OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)],
                    StartIndex = start, Limit = 256
                }, roots);
                var pending = new List<BaseItem>();
                foreach (var item in batch)
                {
                    if (item is not (Movie or Series) || item.IsVirtualItem || !item.IsVisible(user)
                        || !item.GetParents().All(p => p.IsVisible(user, true))) continue;
                    if (!rebuild && prior!.Titles.TryGetValue(item.Id, out var saved)
                        && saved.Stamp == item.DateLastSaved.Ticks && !changed.Contains(item.Id)
                        && !saved.Credits.Keys.Any(changed.Contains))
                        titles.Add(item.Id, saved);
                    else pending.Add(item);
                }
                // Jellyfin resolves the exact person IDs, roles and image tags used by /Items.
                // Keep only searchable attributes, never paths, descriptions or playback data.
                if (pending.Count > 0)
                {
                    var results = dtos.GetBaseItemDtos(pending, options, user).ToDictionary(d => d.Id);
                    foreach (var item in pending)
                    {
                        token.ThrowIfCancellationRequested();
                        var d = results[item.Id];
                        var cast = (d.People ?? []).Where(p => p.Id != Guid.Empty && p.Type.ToString() is "Actor" or "GuestStar")
                            .DistinctBy(p => p.Id).ToArray();
                        var data = JsonSerializer.SerializeToElement(new {
                            Id = item.Id.ToString("N"), d.Name, d.SortName, Type = d.Type.ToString(), d.OriginalTitle,
                            d.ProductionYear, d.CommunityRating, d.ProviderIds, d.Genres, d.ImageTags,
                            People = cast.Select(p => new { Id = p.Id.ToString("N"), p.Name, Type = p.Type.ToString(), p.PrimaryImageTag })
                        });
                        titles.Add(item.Id, new(item.DateLastSaved.Ticks, Hash(data), data,
                            cast.ToDictionary(p => p.Id, p => (string?)p.PrimaryImageTag),
                            d.ImageTags?.GetValueOrDefault(ImageType.Primary),
                            long.TryParse(d.ProviderIds?.GetValueOrDefault("Tmdb"), out var tmdb) && tmdb > 0
                                ? SpotlightWikidata.Title(tmdb, item is Series) : 0));
                    }
                }
                start += batch.Count;
                if (batch.Count < 256) break;
                await Task.Yield();
            }
            if (generation != Volatile.Read(ref _generation)) return null;
            var people = SpotlightPeople.Read(_library, titles.Values.SelectMany(row => row.Credits.Keys),
                rebuild ? null : prior!.People, changed, token);
            var baseGroups = !rebuild && prior!.People.Count == people.Count
                && people.All(p => ReferenceEquals(prior.People.GetValueOrDefault(p.Key), p.Value))
                ? prior.BaseGroups : SpotlightPeople.Group(people.Values, token);
            var groups = _names.Apply(user.Id, people, baseGroups, titles.Values);
            // A change to a different title can join or split this actor. Include
            // the projection in each credit's hash, even for an unchanged raw DTO.
            string Fingerprint(Document row) => groups.Count == 0 || !row.Credits.Keys.Any(groups.ContainsKey)
                ? row.Hash : Hash(new { row.Hash, Actors = row.Credits.Keys.Select(groups.GetValueOrDefault) });
            var hashes = titles.OrderBy(x => x.Key).ToDictionary(x => x.Key, x => Fingerprint(x.Value));
            var version = new Version(Hash(new { scope, groupedCast = true, hashes }), hashes);
            var history = prior == null ? [] : prior.Previous.Prepend(prior.Current)
                .Where(x => x.Revision != version.Revision).Take(4).ToArray();
            var images = new Dictionary<Guid, Picture>();
            long weight = 1 + titles.Count + people.Count + groups.Count + history.Sum(h => (long)h.Hashes.Count);
            foreach (var (id, row) in titles)
            {
                if (!string.IsNullOrEmpty(row.Poster)) images[id] = new(id, row.Poster);
                weight += row.Credits.Count;
                foreach (var (person, tag) in row.Credits)
                    if (!string.IsNullOrEmpty(tag)) images.TryAdd(person, new(id, tag));
            }
            if (generation != Volatile.Read(ref _generation)) return null;
            var result = new Snapshot(scope, generation, now, rebuild ? now : prior!.Rebuilt, version, history, titles, images,
                people, baseGroups, groups);
            _cache.Set(user.Id, result, new MemoryCacheEntryOptions().SetSize(weight).SetSlidingExpiration(TimeSpan.FromHours(2)));
            return result;
        }
        finally { _scan.Release(); }
    }

    internal static Change[] Diff(Snapshot snapshot, Version? baseline)
    {
        if (baseline == snapshot.Current) return [];
        return snapshot.Pages.GetOrAdd(baseline?.Revision ?? "", _ =>
        {
            var changed = new List<Change>();
            foreach (var (id, row) in snapshot.Titles)
                if (baseline?.Hashes.GetValueOrDefault(id) != snapshot.Current.Hashes[id]) changed.Add(new(id, row));
            if (baseline != null)
                foreach (var id in baseline.Hashes.Keys)
                    if (!snapshot.Titles.ContainsKey(id)) changed.Add(new(id, null));
            return changed.ToArray();
        });
    }

    public void Dispose()
    {
        _library.ItemAdded -= Changed;
        _library.ItemUpdated -= Changed;
        _library.ItemRemoved -= Changed;
        _cache.Dispose();
        _scan.Dispose();
        ImageSlots.Dispose();
    }
}
