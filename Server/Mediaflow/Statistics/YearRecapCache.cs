using MediaBrowser.Controller.Library;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Caching.Memory;

namespace Mediaflow.Plugin.Statistics;

// Cache only the small, finished projection. The controller still resolves the user's
// current visibility on every request. Never retain a token, a BaseItem or a live session.
public sealed class YearRecapCache : IDisposable
{
    internal sealed record Key(string Server, Guid Viewer, int Year, string Zone, string Scope, string Visibility);
    internal readonly record struct Stamp(long Database, long Library);
    private sealed record Entry(Stamp Version, Dictionary<string, object?> Value);
    private readonly MemoryCache _results = new(new MemoryCacheOptions { SizeLimit = 64 });
    private readonly ILibraryManager _library;
    private readonly SqliteConnection _monitor;
    private long _libraryRevision;

    public YearRecapCache(PluginDatabase db, ILibraryManager library)
    {
        // SQLite data_version is comparable only across reads on one connection.
        // This observer never writes, so commits from all plugin writers invalidate it.
        _monitor = db.Open();
        _library = library;
        library.ItemAdded += Changed;
        library.ItemUpdated += Changed;
        library.ItemRemoved += Changed;
    }

    private void Changed(object? sender, ItemChangeEventArgs e) => Interlocked.Increment(ref _libraryRevision);

    internal Stamp Version()
    {
        lock (_monitor)
        {
            using var version = _monitor.Command("PRAGMA main.data_version");
            return new Stamp((long)version.ExecuteScalar()!, Interlocked.Read(ref _libraryRevision));
        }
    }

    internal Dictionary<string, object?>? Get(Key key, Stamp version, long until)
    {
        if (!_results.TryGetValue<Entry>(key, out var entry) || entry == null ||
            entry.Version != version || (long)entry.Value["untilUtcMs"]! > until || Version() != version) return null;
        return entry.Value;
    }

    internal void Save(Key key, Stamp version, Dictionary<string, object?> result)
    {
        if (Version() != version) return;
        _results.Set(key, new Entry(version, result), new MemoryCacheEntryOptions().SetSize(1)
            .SetAbsoluteExpiration(TimeSpan.FromSeconds(45)));
    }

    public void Dispose()
    {
        _library.ItemAdded -= Changed;
        _library.ItemUpdated -= Changed;
        _library.ItemRemoved -= Changed;
        _monitor.Dispose();
        _results.Dispose();
    }
}
