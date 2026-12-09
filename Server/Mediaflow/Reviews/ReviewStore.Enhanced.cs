using Mediaflow.Plugin.Statistics;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Reviews;

public sealed partial class ReviewStore
{
    internal const string EnhancedSource = "jellyfinEnhanced";
    private sealed record SyncedReview(string Key, Guid Item, Guid Author, string? Revision);

    internal (int Added, int Updated, int Deleted, int Preserved) ApplyEnhancedSnapshot(
        HashSet<string> sourceKeys, List<(Guid Id, EnhancedReview Row)> mapped, VerifiedEnhancedPolicy policy, CancellationToken token)
    {
        var (shared, inFeed, authors) = policy.Visibility;
        using var connection = _database.Open();
        using var tx = connection.BeginTransaction();
        var known = ReadSyncedReviews(tx);
        var occupied = known.Values.Select(row => (row.Item, row.Author)).ToHashSet();
        var server = Path.GetFileName(_database.DirectoryPath);
        int added = 0, updated = 0, deleted = 0, preserved = 0;

        // A more restrictive Enhanced setting also applies to previously imported reviews with local edits.
        tx.Execute("""
            UPDATE mf_reviews SET shared=min(shared,$shared),in_feed=min(in_feed,$inFeed)
            WHERE source='jellyfinEnhanced' AND (shared>$shared OR in_feed>$inFeed)
            """, ("shared", shared), ("inFeed", inFeed));

        foreach (var (item, incoming) in mapped)
        {
            token.ThrowIfCancellationRequested();
            var key = incoming.Key;
            var author = incoming.Author;
            known.TryGetValue(key, out var previous);
            if (previous != null ? (previous.Item, previous.Author) != (item, author) : occupied.Contains((item, author)))
            {
                preserved++;
                continue;
            }

            var current = CurrentEnhancedTarget(tx, item, author);
            if (previous == null)
            {
                occupied.Add((item, author));
                if (current == null && !WasImported(tx, server, incoming))
                {
                    var revision = WriteEnhancedReview(tx, item, incoming, shared, inFeed, create: true);
                    Remember(tx, key, item, author, revision);
                    added++;
                    continue;
                }

                // Attach a previously imported, identical row to the sync. Reserve a local choice otherwise,
                // including a row previously removed after an offline import.
                var matchingRevision = current is { Source: EnhancedSource } && SameReview(current, incoming) ? current.Revision : null;
                Remember(tx, key, item, author, matchingRevision);
                previous = new(key, item, author, matchingRevision);
            }

            if (current == null || previous.Revision != current.Revision)
            {
                preserved++;
                continue;
            }
            if (SameReview(current, incoming) && current.Shared == shared && current.InFeed == inFeed) continue;
            var nextRevision = WriteEnhancedReview(tx, item, incoming, shared, inFeed, create: false);
            tx.Execute("UPDATE mf_enhanced_review_sync SET revision=$revision WHERE source_key=$key",
                ("revision", nextRevision), ("key", key));
            updated++;
        }

        foreach (var row in known.Values.Where(row => row.Revision != null && !sourceKeys.Contains(row.Key)))
        {
            token.ThrowIfCancellationRequested();
            using var command = tx.Command("""
                DELETE FROM mf_reviews WHERE item_id=$item AND author_id=$author AND revision=$revision AND source='jellyfinEnhanced'
                """, ("item", row.Item.ToString("N")), ("author", row.Author.ToString("N")), ("revision", row.Revision));
            if (command.ExecuteNonQuery() == 0) continue;
            tx.Execute("DELETE FROM mf_enhanced_review_sync WHERE source_key=$key", ("key", row.Key));
            deleted++;
        }

        token.ThrowIfCancellationRequested();
        tx.Execute("""
            INSERT INTO mf_enhanced_review_policy VALUES(1,$length,$ticks,$shared,$feed,$hidden,$disabled)
            ON CONFLICT(id) DO UPDATE SET file_length=excluded.file_length,file_write_ticks=excluded.file_write_ticks,
                shared=excluded.shared,in_feed=excluded.in_feed,hide_hidden=excluded.hide_hidden,hide_disabled=excluded.hide_disabled
            """, ("length", policy.Stamp.Length), ("ticks", policy.Stamp.WriteTicks), ("shared", shared),
            ("feed", inFeed), ("hidden", authors.HideHidden), ("disabled", authors.HideDisabled));
        tx.Commit();
        Volatile.Write(ref _enhancedPolicy, policy);
        return (added, updated, deleted, preserved);
    }

    private static Dictionary<string, SyncedReview> ReadSyncedReviews(SqliteTransaction tx)
    {
        using var command = tx.Command("SELECT source_key,item_id,author_id,revision FROM mf_enhanced_review_sync");
        using var reader = command.ExecuteReader();
        var rows = new Dictionary<string, SyncedReview>(StringComparer.Ordinal);
        while (reader.Read())
        {
            var key = reader.GetString(0);
            rows.Add(key, new(key, Guid.Parse(reader.GetString(1)), Guid.Parse(reader.GetString(2)),
                reader.IsDBNull(3) ? null : reader.GetString(3)));
        }
        return rows;
    }

    private static ReviewRow? CurrentEnhancedTarget(SqliteTransaction tx, Guid item, Guid author)
    {
        using var command = tx.Command("SELECT " + Columns + " FROM mf_reviews WHERE item_id=$item AND author_id=$author",
            ("item", item.ToString("N")), ("author", author.ToString("N")));
        return ReadRows(command).SingleOrDefault();
    }

    private static bool WasImported(SqliteTransaction tx, string server, EnhancedReview incoming)
    {
        using var command = tx.Command("""
            SELECT 1 FROM mf_review_imports WHERE server_id=$server AND source_key IN ($original,$canonical) LIMIT 1
            """, ("server", server), ("original", incoming.OriginalKey), ("canonical", incoming.Key));
        return command.ExecuteScalar() != null;
    }

    private static bool SameReview(ReviewRow saved, EnhancedReview incoming) => saved.Content == incoming.Content
        && saved.Rating == incoming.Rating && saved.CreatedAt == incoming.CreatedAt && saved.UpdatedAt == incoming.UpdatedAt;

    private static void Remember(SqliteTransaction tx, string key, Guid item, Guid author, string? revision) =>
        tx.Execute("INSERT INTO mf_enhanced_review_sync(source_key,item_id,author_id,revision) VALUES($key,$item,$author,$revision)",
            ("key", key), ("item", item.ToString("N")), ("author", author.ToString("N")), ("revision", revision));

    private static string WriteEnhancedReview(SqliteTransaction tx, Guid item, EnhancedReview row, bool shared, bool inFeed, bool create)
    {
        var revision = Guid.NewGuid().ToString("N");
        tx.Execute(create ? """
            INSERT INTO mf_reviews(item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source)
            VALUES($item,$author,$content,$rating,$created,$updated,$ms,$revision,$shared,$feed,'jellyfinEnhanced')
            """ : """
            UPDATE mf_reviews SET content=$content,rating=$rating,created_at=$created,updated_at=$updated,
                updated_ms=$ms,revision=$revision,shared=$shared,in_feed=$feed WHERE item_id=$item AND author_id=$author
            """, ("item", item.ToString("N")), ("author", row.Author.ToString("N")), ("content", row.Content),
            ("rating", row.Rating), ("created", row.CreatedAt), ("updated", row.UpdatedAt), ("ms", row.UpdatedMs),
            ("revision", revision), ("shared", shared), ("feed", inFeed));
        return revision;
    }
}
