using System.Globalization;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;

namespace Mediaflow.Plugin.Spotlight;

internal static partial class SpotlightPeople
{
    internal static Dictionary<Guid, Fact> Read(ILibraryManager library, IEnumerable<Guid> cast,
        Dictionary<Guid, Fact>? previous, HashSet<Guid> changed, CancellationToken token)
    {
        var facts = new Dictionary<Guid, Fact>();
        var needed = new List<Guid>();
        foreach (var id in cast.Distinct())
        {
            if (!changed.Contains(id) && previous != null && previous.TryGetValue(id, out var saved)) facts.Add(id, saved);
            else needed.Add(id);
        }
        foreach (var batch in needed.Chunk(256))
        {
            token.ThrowIfCancellationRequested();
            var items = library.GetItemList(new InternalItemsQuery {
                ItemIds = batch, IncludeItemTypes = [BaseItemKind.Person],
                EnableTotalRecordCount = false, GroupByPresentationUniqueKey = false
            });
            foreach (var person in items.OfType<Person>())
            {
                if (!batch.Contains(person.Id) || string.IsNullOrWhiteSpace(person.Name)) continue;
                facts[person.Id] = new(person.Id, person.Name, person.OriginalTitle, Provider(person, "Tmdb"), Provider(person, "Imdb"),
                    person.PremiereDate?.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                    person.PremiereDate is { Hour: >= 12, Minute: 0, Second: 0 });
            }
        }
        return facts;
    }

    internal static string? Provider(Person person, string name)
    {
        if (person.ProviderIds?.TryGetValue(name, out var raw) != true) return null;
        raw = raw?.Trim();
        if (string.IsNullOrEmpty(raw)) return null;
        var imdb = name == "Imdb";
        if (imdb && !raw.StartsWith("nm", StringComparison.OrdinalIgnoreCase)) return null;
        if (!long.TryParse(imdb ? raw.AsSpan(2) : raw.AsSpan(), NumberStyles.None,
                           CultureInfo.InvariantCulture, out var value) || value <= 0) return null;
        return (imdb ? "nm" : "") + value.ToString(CultureInfo.InvariantCulture);
    }
}
