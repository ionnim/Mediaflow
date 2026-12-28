using System.Collections.Concurrent;
using System.Text.Json;
using System.Security.Cryptography;

namespace Mediaflow.Plugin.Spotlight;

public sealed partial class SpotlightIndex
{
    private static string Hash<T>(T value) => Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(value)));
    internal sealed record Document(long Stamp, string TitleHash, JsonElement Data, Dictionary<Guid, Credit> Credits,
        string? Poster, long TmdbTitle, bool Collection);
    internal sealed record Version(string Revision, Dictionary<Guid, string> Hashes,
        string Separate, Dictionary<Guid, string> Titles, Dictionary<Guid, string> Persons);
    internal sealed record Credit(string Name, string? Tag, bool Actor, bool Director);
    internal sealed record PersonRow(Guid Proof, Credit Credit, SpotlightPeople.Identity? Identity)
    {
        internal JsonElement Project(Guid id) => JsonSerializer.SerializeToElement(new {
            Id = id.ToString("N"), Credit.Name, Type = Credit.Actor ? "Actor" : "Director",
            Credit.Director, PrimaryImageTag = Credit.Tag, SpotlightIdentity = Identity
        });
    }

    // One immutable revision covers two sets of rows. Changes in a spelling, photo
    // or identity group never require resending the titles that credit the person.
    internal sealed record SeparateFeed(Dictionary<Guid, PersonRow> People,
        Dictionary<Guid, string> Titles, Dictionary<Guid, string> Persons)
    {
        internal int Count => Titles.Count + Persons.Count;
        internal ConcurrentDictionary<string, Delta[]> Pages { get; } = new();

        internal static SeparateFeed Build(Dictionary<Guid, Document> titles,
            Dictionary<Guid, SpotlightPeople.Identity> groups)
        {
            var people = new Dictionary<Guid, PersonRow>();
            foreach (var (title, document) in titles)
                foreach (var (id, credit) in document.Credits)
                {
                    if (!people.TryGetValue(id, out var saved))
                        people[id] = new(title, credit, groups.GetValueOrDefault(id));
                    else
                    {
                        var first = saved.Credit;
                        if (!first.Actor && credit.Actor || !first.Director && credit.Director
                            || first.Tag == null && credit.Tag != null)
                            people[id] = saved with { Credit = first with {
                                Actor = first.Actor || credit.Actor, Director = first.Director || credit.Director,
                                Tag = first.Tag ?? credit.Tag } };
                    }
                }
            return new(people, titles.ToDictionary(t => t.Key, t => t.Value.TitleHash),
                people.ToDictionary(p => p.Key, p => Hash(new { p.Value.Credit, p.Value.Identity })));
        }

        internal Delta[] Diff(Version? previous) => Pages.GetOrAdd(previous?.Revision ?? "", _ =>
        {
            var changed = new List<Delta>();
            void Compare(Dictionary<Guid, string> now, Dictionary<Guid, string>? then, bool person)
            {
                foreach (var (id, hash) in now)
                    if (then?.GetValueOrDefault(id) != hash) changed.Add(new(id, person, false));
                if (then != null)
                    foreach (var id in then.Keys)
                        if (!now.ContainsKey(id)) changed.Add(new(id, person, true));
            }
            Compare(Titles, previous?.Titles, false);
            Compare(Persons, previous?.Persons, true);
            return changed.ToArray();
        });
    }

    internal readonly record struct Delta(Guid Id, bool Person, bool Removed);
}
