using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;

namespace Mediaflow.Plugin.Reviews;

public static class ReviewServices
{
    public static void AddReviews(IServiceCollection services) => services.AddSingleton<ReviewStore>();
}

public sealed record ReviewRow(long Ordinal, Guid ItemId, Guid AuthorId, string Content,
    double? Rating, string CreatedAt, string UpdatedAt, long UpdatedMs, string Revision,
    bool Shared, bool InFeed, string Source);

internal sealed record ReviewAuthorVisibility(bool HideHidden, bool HideDisabled)
{
    internal static ReviewAuthorVisibility Restricted { get; } = new(true, true);
}

public sealed partial class ReviewStore
{
    private readonly PluginDatabase _database;
    private ReviewAuthorVisibility _enhancedVisibility = ReviewAuthorVisibility.Restricted;

    internal ReviewAuthorVisibility EnhancedVisibility => Volatile.Read(ref _enhancedVisibility);

    internal void SetEnhancedVisibility(ReviewAuthorVisibility visibility) => Volatile.Write(ref _enhancedVisibility, visibility);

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
    }

    private const string Columns = "ordinal,item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source";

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

    public List<ReviewRow> Recent(Guid? item, Guid? author, long beforeMs, long beforeOrdinal, int take)
    {
        using var connection = _database.Open();
        using var command = connection.CreateCommand();
        string filter = item.HasValue ? "item_id=$item" :
            author.HasValue ? "author_id=$author AND rating IS NOT NULL" : "in_feed=1";
        command.CommandText = $"""
            SELECT {Columns} FROM mf_reviews WHERE {filter}
            AND (updated_ms, ordinal) < ($ms, $ordinal)
            ORDER BY updated_ms DESC, ordinal DESC LIMIT $limit
            """;
        if (item.HasValue) command.Parameters.AddWithValue("$item", item.Value.ToString("N"));
        if (author.HasValue) command.Parameters.AddWithValue("$author", author.Value.ToString("N"));
        command.Parameters.AddWithValue("$ms", beforeMs);
        command.Parameters.AddWithValue("$ordinal", beforeOrdinal);
        command.Parameters.AddWithValue("$limit", take);
        return ReadRows(command);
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
                reader.GetBoolean(10), reader.GetString(11)));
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
            command.Parameters.AddWithValue("$date", now.ToString("O"));
            command.Parameters.AddWithValue("$ms", now.ToUnixTimeMilliseconds());
            command.Parameters.AddWithValue("$revision", Guid.NewGuid().ToString("N"));
            command.CommandText = expectedRevision == null
                ? """
                    INSERT INTO mf_reviews (item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source)
                    VALUES ($item,$author,$text,$rating,$date,$date,$ms,$revision,1,1,'mediaflow')
                    ON CONFLICT(item_id,author_id) DO NOTHING
                    """
                : """
                    UPDATE mf_reviews SET content=$text,rating=$rating,updated_at=$date,updated_ms=$ms,revision=$revision
                    WHERE item_id=$item AND author_id=$author AND revision=$expected
                    """;
        }
        return command.ExecuteNonQuery() == 1;
    }
}
