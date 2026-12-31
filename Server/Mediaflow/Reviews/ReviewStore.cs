using Mediaflow.Plugin.Statistics;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

namespace Mediaflow.Plugin.Reviews;

public static class ReviewServices
{
    public static void AddReviews(IServiceCollection services)
    {
        services.AddSingleton<ReviewStore>();
        services.AddSingleton<EnhancedReviewSync>();
        services.AddHostedService(sp => sp.GetRequiredService<EnhancedReviewSync>());
        services.Configure<MvcOptions>(options => options.Filters.Add<EnhancedReviewWriteFilter>());
    }
}

public sealed record ReviewRow(long Ordinal, Guid ItemId, Guid AuthorId, string Content,
    double? Rating, string CreatedAt, string UpdatedAt, long UpdatedMs, string Revision,
    bool Shared, bool InFeed, string Source, bool IsSpoiler);

internal sealed record ReactionCounts(int Likes, int Dislikes, int Mine)
{
    internal static readonly ReactionCounts Empty = new(0, 0, 0);
}

internal sealed record ReviewAuthorVisibility(bool HideHidden, bool HideDisabled)
{
    internal static ReviewAuthorVisibility Restricted { get; } = new(true, true);
}

internal readonly record struct EnhancedFileStamp(long Length, long WriteTicks)
{
    internal static EnhancedFileStamp Read(string path)
    {
        var file = new FileInfo(path);
        return new(file.Length, file.LastWriteTimeUtc.Ticks);
    }
}

internal sealed record EnhancedReviewVisibility(bool Shared, bool InFeed, ReviewAuthorVisibility Authors)
{
    internal static EnhancedReviewVisibility Restricted { get; } = new(false, false, ReviewAuthorVisibility.Restricted);
    internal static EnhancedReviewVisibility Offline { get; } = new(true, true, ReviewAuthorVisibility.Restricted);
}

internal sealed record VerifiedEnhancedPolicy(EnhancedFileStamp Stamp, EnhancedReviewVisibility Visibility);

public sealed partial class ReviewStore
{
    private readonly PluginDatabase _database;
    private VerifiedEnhancedPolicy? _enhancedPolicy;

    internal VerifiedEnhancedPolicy? EnhancedPolicy => Volatile.Read(ref _enhancedPolicy);

    public ReviewStore(PluginDatabase database)
    {
        _database = database;
        using var connection = _database.Open();
        using var command = connection.CreateCommand();
        using var stream = typeof(ReviewStore).Assembly.GetManifestResourceStream("Mediaflow.Plugin.Reviews.reviews.sql")
            ?? throw new InvalidOperationException("Missing review schema.");
        using var reader = new StreamReader(stream);
        command.CommandText = reader.ReadToEnd();
        command.ExecuteNonQuery();
        command.CommandText = "SELECT 1 FROM pragma_table_info('mf_reviews') WHERE name='is_spoiler'";
        if (command.ExecuteScalar() == null)
        {
            using var migration = connection.BeginTransaction();
            command.Transaction = migration;
            if (command.ExecuteScalar() == null)
            {
                command.CommandText = "ALTER TABLE mf_reviews ADD COLUMN is_spoiler INTEGER NOT NULL DEFAULT 0";
                command.ExecuteNonQuery();
            }
            migration.Commit();
            command.Transaction = null;
        }
        command.CommandText = "SELECT file_length,file_write_ticks,shared,in_feed,hide_hidden,hide_disabled FROM mf_enhanced_review_policy WHERE id=1";
        using var policy = command.ExecuteReader();
        if (policy.Read())
            _enhancedPolicy = new(new(policy.GetInt64(0), policy.GetInt64(1)),
                new(policy.GetBoolean(2), policy.GetBoolean(3), new(policy.GetBoolean(4), policy.GetBoolean(5))));
    }

    private const string Columns = "ordinal,item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source,is_spoiler";

    internal bool HasPersonalRating(Guid item, Guid viewer)
    {
        using var connection = _database.Open();
        using var query = connection.CreateCommand();
        query.CommandText = "SELECT 1 FROM mf_reviews WHERE item_id=$item AND author_id=$viewer AND rating IS NOT NULL";
        query.Parameters.AddWithValue("$item", item.ToString("N"));
        query.Parameters.AddWithValue("$viewer", viewer.ToString("N"));
        return query.ExecuteScalar() != null;
    }

    public IEnumerable<(Guid Item, Guid Author, bool Shared, double Rating, string Source)> Rated(IReadOnlyCollection<Guid> ids)
    {
        using var connection = _database.Open();
        using var command = connection.CreateCommand();
        // One indexed range per visible title. Do not fetch text when a poster asks for a score.
        string idsJson = System.Text.Json.JsonSerializer.Serialize(ids.Select(id => id.ToString("N")));
        command.CommandText = """
            SELECT item_id,author_id,shared,rating,source FROM mf_reviews
            WHERE item_id IN (SELECT value FROM json_each($ids)) AND rating IS NOT NULL
            """;
        command.Parameters.AddWithValue("$ids", idsJson);
        using var reader = command.ExecuteReader();
        while (reader.Read())
            yield return (Guid.Parse(reader.GetString(0)), Guid.Parse(reader.GetString(1)),
                reader.GetBoolean(2), reader.GetDouble(3), reader.GetString(4));
    }

    internal ReviewRow? Find(Guid item, Guid author)
    {
        using var connection = _database.Open();
        using var command = connection.Command($"SELECT {Columns} FROM mf_reviews WHERE item_id=$item AND author_id=$author",
            ("item", item.ToString("N")), ("author", author.ToString("N")));
        return ReadRows(command).SingleOrDefault();
    }

    internal List<ReviewRow> Recent(Guid? item, Guid? author, long beforeMs, long beforeOrdinal, int take,
        bool feed = false, bool withText = false, string order = "recent", int beforeRank = 11)
    {
        using var connection = _database.Open();
        using var command = connection.CreateCommand();
        string filter = feed ? "in_feed=1" : item.HasValue ? "item_id=$item" : "rating IS NOT NULL";
        if (author.HasValue) filter += " AND author_id=$author";
        if (withText) filter += " AND content<>''";
        // Descending tuples keep text-only posts after rated ones in both orders.
        // Rank expressions match the two partial indexes in reviews.sql.
        string rank = order switch { "high" => "coalesce(2*rating,0)", "low" => "coalesce(-2*rating,-11)", _ => "" };
        // SQLite can seek into the expression index with the scalar upper bound.
        string before = rank == "" ? "(updated_ms,ordinal) < ($ms,$ordinal)"
            : $"{rank} <= $rank AND ({rank},updated_ms,ordinal) < ($rank,$ms,$ordinal)";
        string sort = rank == "" ? "" : rank + " DESC,";
        command.CommandText = $"""
            SELECT {Columns} FROM mf_reviews WHERE {filter}
            AND {before}
            ORDER BY {sort}updated_ms DESC, ordinal DESC LIMIT $limit
            """;
        if (item.HasValue) command.Parameters.AddWithValue("$item", item.Value.ToString("N"));
        if (author.HasValue) command.Parameters.AddWithValue("$author", author.Value.ToString("N"));
        if (rank != "") command.Parameters.AddWithValue("$rank", beforeRank);
        command.Parameters.AddWithValue("$ms", beforeMs);
        command.Parameters.AddWithValue("$ordinal", beforeOrdinal);
        command.Parameters.AddWithValue("$limit", take);
        return ReadRows(command);
    }

    internal Dictionary<long, ReactionCounts> Reactions(IEnumerable<ReviewRow> rows, Guid viewer)
    {
        var ids = rows.Select(row => new { row.Ordinal, row.Revision }).Distinct().ToArray();
        if (ids.Length == 0) return [];
        using var connection = _database.Open();
        using var command = connection.Command("""
            SELECT r.ordinal,sum(v.value=1),sum(v.value=-1),sum(CASE WHEN v.viewer_id=$viewer THEN v.value ELSE 0 END)
            FROM json_each($ids) j JOIN mf_reviews r
              ON r.ordinal=json_extract(j.value,'$.Ordinal') AND r.revision=json_extract(j.value,'$.Revision')
            JOIN mf_review_reactions v ON v.review_ordinal=r.ordinal
            GROUP BY r.ordinal
            """, ("ids", System.Text.Json.JsonSerializer.Serialize(ids)), ("viewer", viewer.ToString("N")));
        using var reader = command.ExecuteReader();
        var result = new Dictionary<long, ReactionCounts>();
        while (reader.Read()) result.Add(reader.GetInt64(0), new(reader.GetInt32(1), reader.GetInt32(2), reader.GetInt32(3)));
        return result;
    }

    internal ReactionCounts? React(ReviewRow target, Guid viewer, int value)
    {
        using var connection = _database.Open();
        using var tx = connection.BeginTransaction();
        // Recheck identity, revision and sharing under the SQLite write lock.
        using var check = tx.Command("""
            SELECT 1 FROM mf_reviews WHERE ordinal=$id AND revision=$revision AND shared=$shared
            AND author_id=$author AND item_id=$item AND author_id<>$viewer
            """, ("id", target.Ordinal), ("revision", target.Revision), ("shared", target.Shared),
            ("author", target.AuthorId.ToString("N")), ("item", target.ItemId.ToString("N")), ("viewer", viewer.ToString("N")));
        if (check.ExecuteScalar() == null) return null;
        if (value == 0)
            tx.Execute("DELETE FROM mf_review_reactions WHERE review_ordinal=$id AND viewer_id=$viewer",
                ("id", target.Ordinal), ("viewer", viewer.ToString("N")));
        else
            tx.Execute("""
                INSERT INTO mf_review_reactions (review_ordinal,viewer_id,value) VALUES ($id,$viewer,$value)
                ON CONFLICT(review_ordinal,viewer_id) DO UPDATE SET value=excluded.value
                """, ("id", target.Ordinal), ("viewer", viewer.ToString("N")), ("value", value));
        using var command = tx.Command("""
            SELECT count(*) FILTER(WHERE value=1),count(*) FILTER(WHERE value=-1)
            FROM mf_review_reactions WHERE review_ordinal=$id
            """, ("id", target.Ordinal));
        ReactionCounts counts;
        using (var reader = command.ExecuteReader())
        {
            reader.Read();
            counts = new(reader.GetInt32(0), reader.GetInt32(1), value);
        }
        tx.Commit();
        return counts;
    }

    private static List<ReviewRow> ReadRows(SqliteCommand command)
    {
        using var reader = command.ExecuteReader();
        var rows = new List<ReviewRow>();
        while (reader.Read())
        {
            rows.Add(new(reader.GetInt64(0), Guid.Parse(reader.GetString(1)), Guid.Parse(reader.GetString(2)),
                reader.GetString(3), reader.IsDBNull(4) ? null : reader.GetDouble(4), reader.GetString(5),
                reader.GetString(6), reader.GetInt64(7), reader.GetString(8), reader.GetBoolean(9),
                reader.GetBoolean(10), reader.GetString(11), reader.GetBoolean(12)));
        }
        return rows;
    }

    public bool Mutate(Guid itemId, Guid authorId, ReviewInput? input, string? expectedRevision)
    {
        using var connection = _database.Open();
        using var command = connection.CreateCommand();
        command.Parameters.AddWithValue("$item", itemId.ToString("N"));
        command.Parameters.AddWithValue("$author", authorId.ToString("N"));
        if (input == null || expectedRevision != null)
            command.Parameters.AddWithValue("$expected", (object?)expectedRevision ?? DBNull.Value);
        if (input == null)
        {
            command.CommandText = "DELETE FROM mf_reviews WHERE item_id=$item AND author_id=$author AND revision=$expected";
        }
        else
        {
            var now = DateTimeOffset.UtcNow;
            command.Parameters.AddWithValue("$text", input.Content?.Trim() ?? "");
            command.Parameters.AddWithValue("$rating", (object?)input.Rating ?? DBNull.Value);
            command.Parameters.AddWithValue("$spoiler", (object?)input.IsSpoiler ?? DBNull.Value);
            command.Parameters.AddWithValue("$date", now.ToString("O"));
            command.Parameters.AddWithValue("$ms", now.ToUnixTimeMilliseconds());
            command.Parameters.AddWithValue("$revision", Guid.NewGuid().ToString("N"));
            command.CommandText = expectedRevision == null
                ? """
                    INSERT INTO mf_reviews (item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source,is_spoiler)
                    VALUES ($item,$author,$text,$rating,$date,$date,$ms,$revision,1,1,'mediaflow',COALESCE($spoiler,0))
                    ON CONFLICT(item_id,author_id) DO NOTHING
                    """
                : """
                    UPDATE mf_reviews SET content=$text,rating=$rating,updated_at=$date,updated_ms=$ms,revision=$revision,
                        is_spoiler=CASE WHEN $text='' THEN 0 ELSE COALESCE($spoiler,is_spoiler) END
                    WHERE item_id=$item AND author_id=$author AND revision=$expected
                    """;
        }
        return command.ExecuteNonQuery() == 1;
    }
}
