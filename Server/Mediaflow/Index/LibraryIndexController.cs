using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Jellyfin.Database.Implementations.Entities;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

[Authorize, ApiController, Route("Mediaflow/v1/index")]
public sealed class LibraryIndexController(LibraryIndexStore store, ViewerAccess access,
    ILibraryManager library, IUserDataManager userData, IUserManager users, IServerApplicationHost host) : ControllerBase
{
    [HttpGet]
    public IActionResult Get([FromQuery] string? revision = null, [FromQuery] Guid? after = null,
        [FromQuery] int limit = 128, [FromQuery] bool vectors = true)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        if (limit is < 1 or > 128 || (after != null && revision == null)) return BadRequest();
        using var c = store.Open();
        using var tx = c.BeginTransaction(deferred: true);
        using var state = Query(c, "SELECT version FROM idx_state", tx);
        var generation = (string)state.ExecuteScalar()!;
        if (generation.Length == 0) return StatusCode(503);
        var version = ViewerRevision(generation, user);
        if (revision != null && version != revision) return Conflict();
        var rows = new List<object>(limit);
        string? next = null;
        var cursor = after?.ToString("N") ?? "";
        while (rows.Count < limit)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            using var keys = Query(c, "SELECT id FROM idx_movie WHERE id>$cursor ORDER BY id LIMIT 128", tx, ("$cursor", cursor));
            var ids = new List<Guid>(128);
            using (var rd = keys.ExecuteReader()) while (rd.Read()) ids.Add(Guid.Parse(rd.GetString(0)));
            if (ids.Count == 0) break;
            var visible = access.VisibleIds(user, ids);
            foreach (var id in ids.Where(visible.Contains))
            {
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
                var item = library.GetItemById(id);
                if (item == null) continue;
                using var record = Query(c, """
                    SELECT item,coalesce(manual,moods), manual IS NOT NULL,
                        CASE WHEN $v AND length(vector)>0 THEN vector END FROM idx_movie WHERE id=$id
                    """, tx, ("$id", id.ToString("N")), ("$v", vectors));
                using var reader = record.ExecuteReader();
                if (!reader.Read()) continue;
                var json = JsonNode.Parse(reader.GetString(0))!.AsObject();
                var playback = userData.GetUserData(user, item);
                json["UserData"] = JsonSerializer.SerializeToNode(new {
                    Played = playback?.Played ?? false, IsFavorite = playback?.IsFavorite ?? false,
                    PlaybackPositionTicks = playback?.PlaybackPositionTicks ?? 0L, Rating = playback?.Rating
                });
                rows.Add(new {
                    item = json, moods = JsonSerializer.Deserialize<string[]>(reader.GetString(1)),
                    moodSource = reader.GetBoolean(2) ? "administrator" : MoodRules.Method,
                    vector = reader.IsDBNull(3) ? null : (byte[])reader[3]
                });
                if (rows.Count == limit) { next = id.ToString("N"); break; }
            }
            cursor = ids[^1].ToString("N");
            if (ids.Count < 128) break;
        }
        var fresh = access.Current(User);
        if (fresh == null) return Forbid();
        if (ViewerRevision(generation, fresh) != version) return Conflict();
        return Ok(new {
            schema = 1, revision = version, serverId = host.SystemId, userId = user.Id.ToString("N"),
            model = "harrier", sha256 = MovieDocument.Harrier, dimensions = MovieDocument.Dimensions,
            normalization = MovieDocument.Normalization, moodSchema = 2, rows, next
        });
    }

    private string ViewerRevision(string generation, User user) =>
        Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(
            new { generation, user.Id, users.GetUserDto(user).Policy })));

    [HttpGet("status"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Status()
    {
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        using var c = store.Open();
        using var cmd = Query(c, """
            SELECT count(*), count(*) FILTER(WHERE length(vector)>0), count(*) FILTER(WHERE vector IS NULL),
                count(*) FILTER(WHERE length(vector)=0), (SELECT version FROM idx_state)
            FROM idx_movie
            """);
        using var reader = cmd.ExecuteReader();
        reader.Read();
        return Ok(new { scan = store.Scan, movies = reader.GetInt64(0), encoded = reader.GetInt64(1),
            pending = reader.GetInt64(2), overContext = reader.GetInt64(3), revision = reader.GetString(4) });
    }

    [HttpPut("{id:guid}/moods"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Correct(Guid id, [FromBody] string[] labels) => SetLabels(id, labels);

    [HttpDelete("{id:guid}/moods"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Reset(Guid id) => SetLabels(id, null);

    private IActionResult SetLabels(Guid id, string[]? labels)
    {
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        if (!access.VisibleIds(user, [id]).Contains(id)) return NotFound();
        if (labels != null && (labels.Length > 2 || labels.Any(l => l == null || !MoodRules.Cues.ContainsKey(l))
            || labels.Distinct().Count() != labels.Length)) return BadRequest();
        using var c = store.Open();
        using var tx = c.BeginTransaction();
        using var exists = Query(c, "SELECT 1 FROM idx_movie WHERE id=$id", tx, ("$id", id.ToString("N")));
        if (exists.ExecuteScalar() == null) return NotFound();
        using var edit = Query(c, "UPDATE idx_movie SET manual=$m WHERE id=$id AND manual IS NOT $m", tx,
            ("$m", labels == null ? null : JsonSerializer.Serialize(labels)), ("$id", id.ToString("N")));
        if (edit.ExecuteNonQuery() > 0) Bump(c, tx);
        tx.Commit();
        return NoContent();
    }
}
