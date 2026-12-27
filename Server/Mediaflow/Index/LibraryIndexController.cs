using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

[Authorize, ApiController, Route("Mediaflow/v1/index")]
public sealed class LibraryIndexController(LibraryIndexStore store, ViewerAccess access, HarrierTask harrier, HarrierCuda cuda,
    IUserDataManager userData, IUserManager users, IServerApplicationHost host) : ControllerBase
{
    [HttpGet]
    public IActionResult Get([FromQuery] string? revision = null, [FromQuery] Guid? after = null,
        [FromQuery] int limit = 128, [FromQuery] bool vectors = true, [FromQuery] string? validation = null)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        if (limit is < 1 or > 128 || (after != null && revision == null)
            || (validation != null && (after != null || revision != null || validation.Length != 64))) return BadRequest();
        using var c = store.Open();
        using var tx = c.BeginTransaction(deferred: true);
        using var state = Query(c, "SELECT version FROM idx_state", tx);
        var generation = (string)state.ExecuteScalar()!;
        var asset = Encoder(c, tx);
        if (generation.Length == 0) return StatusCode(503);
        var version = ViewerRevision(generation, user);
        if (revision != null && version != revision) return Conflict();
        var rows = new List<object>(limit);
        string? next = null;
        var roots = access.AvailableRoots(user);
        var validationAtStart = Validation(version, user, roots);
        IActionResult Page(string? validated, bool unchanged = false) => Ok(new {
            schema = 1, revision = version, serverId = host.SystemId, userId = user.Id.ToString("N"),
            model = "harrier", sha256 = asset.Sha256, dimensions = HarrierRuntime.Dimensions(asset),
            normalization = MovieDocument.Normalization, moodSchema = 2, rows, next, validation = validated, unchanged
        });
        if (validation != null && validation == validationAtStart)
        {
            var current = access.Current(User);
            if (current == null) return Forbid();
            var currentVersion = ViewerRevision(generation, current);
            if (currentVersion != version || Validation(currentVersion, current, access.AvailableRoots(current)) != validation)
                return Conflict();
            return Page(validation, unchanged: true);
        }
        var cursor = after?.ToString("N") ?? "";
        while (roots.Count > 0 && rows.Count < limit)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            using var keys = Query(c, "SELECT id FROM idx_movie WHERE id>$cursor ORDER BY id LIMIT 128", tx, ("$cursor", cursor));
            var ids = new List<Guid>(128);
            using (var rd = keys.ExecuteReader()) while (rd.Read()) ids.Add(Guid.Parse(rd.GetString(0)));
            if (ids.Count == 0) break;
            var visible = access.VisibleItems(user, ids, roots).DistinctBy(item => item.Id).ToDictionary(item => item.Id);
            var allowed = ids.Where(visible.ContainsKey).Take(limit - rows.Count).ToArray();
            if (allowed.Length != 0)
            {
#if NET10_0_OR_GREATER
                var playbackById = userData.GetUserDataBatch(allowed.Select(id => visible[id]).ToArray(), user);
#endif
                using var record = Query(c, """
                    SELECT id,item,coalesce(manual,moods),manual IS NOT NULL,
                        CASE WHEN $v AND length(vector)>0 THEN vector END
                    FROM idx_movie WHERE id IN (SELECT value FROM json_each($ids)) ORDER BY id
                    """, tx, ("$ids", JsonSerializer.Serialize(allowed.Select(id => id.ToString("N")))), ("$v", vectors));
                using var reader = record.ExecuteReader();
                while (reader.Read())
                {
                    HttpContext.RequestAborted.ThrowIfCancellationRequested();
                    var id = reader.GetString(0);
                    var json = JsonNode.Parse(reader.GetString(1))!.AsObject();
#if NET10_0_OR_GREATER
                    var playback = playbackById.GetValueOrDefault(Guid.Parse(id));
#else
                    var playback = userData.GetUserData(user, visible[Guid.Parse(id)]);
#endif
                    json["UserData"] = JsonSerializer.SerializeToNode(new {
                        Played = playback?.Played ?? false, IsFavorite = playback?.IsFavorite ?? false,
                        PlaybackPositionTicks = playback?.PlaybackPositionTicks ?? 0L, Rating = playback?.Rating
                    });
                    rows.Add(new {
                        item = json, moods = JsonSerializer.Deserialize<string[]>(reader.GetString(2)),
                        moodSource = reader.GetBoolean(3) ? "administrator" : MoodRules.Method,
                        vector = reader.IsDBNull(4) ? null : (byte[])reader[4]
                    });
                    if (rows.Count == limit) next = id;
                }
            }
            cursor = ids[^1].ToString("N");
            if (ids.Count < 128) break;
        }
        var fresh = access.Current(User);
        if (fresh == null) return Forbid();
        if (ViewerRevision(generation, fresh) != version) return Conflict();
        return Page(validationAtStart != null && Validation(version, fresh, access.AvailableRoots(fresh)) == validationAtStart
            ? validationAtStart : null);
    }

    private string? Validation(string revision, User user, List<BaseItem> roots)
    {
#if NET10_0_OR_GREATER
        // The root list already handles folder permissions. Per-title restrictions still require a fresh read.
        if (user.MaxParentalRatingScore.HasValue || user.GetPreference(PreferenceKind.BlockedTags).Length > 0
            || user.GetPreference(PreferenceKind.AllowedTags).Length > 0 || user.GetPreference(PreferenceKind.BlockUnratedItems).Length > 0
            || store.ValidationState(user.Id) is not { } state) return null;
        return Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(new {
            revision, state.Instance, state.Library, state.Viewer,
            roots = roots.OrderBy(root => root.Id).Select(root => new { root.Id, root.PhysicalLocations }),
            epoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds() / 600
        })));
#else
        return null;
#endif
    }

    private string ViewerRevision(string generation, User user) =>
        Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(
            new { generation, user.Id, users.GetUserDto(user).Policy })));

    public sealed record Search(string? Text);

    [HttpPost("query"), RequestSizeLimit(4096)]
    public async Task<IActionResult> Embed([FromBody] Search search, CancellationToken token)
    {
        if (access.Current(User) == null) return Forbid();
        if (string.IsNullOrWhiteSpace(search.Text) || search.Text.Length > 512 || search.Text.Any(char.IsControl))
            return BadRequest();
        var vector = await harrier.QueryVector(search.Text, token);
        if (vector == null) return StatusCode(503);
        Response.Headers.CacheControl = "no-store";
        return Ok(new { vector = vector.Value.Vector, sha256 = vector.Value.Sha256 });
    }

    [HttpGet("status"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Status()
    {
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        using var c = store.Open();
        Response.Headers.CacheControl = "no-store";
        using var tx = c.BeginTransaction(deferred: true);
        var asset = Encoder(c, tx);
        using var cmd = Query(c, """
            SELECT count(*), count(*) FILTER(WHERE length(vector)>0), count(*) FILTER(WHERE vector IS NULL),
                count(*) FILTER(WHERE length(vector)=0), (SELECT version FROM idx_state)
            FROM idx_movie
            """, tx);
        using var reader = cmd.ExecuteReader();
        reader.Read();
        return Ok(new { scan = store.Scan, worker = harrier.State, model = asset.Name, update = harrier.UpdateStatus(),
            format = asset.Format, dimensions = HarrierRuntime.Dimensions(asset), movies = reader.GetInt64(0), encoded = reader.GetInt64(1),
            hardware = harrier.HardwareStatus(reader.GetInt64(2)), cuda = cuda.Status(),
            pending = reader.GetInt64(2), overContext = reader.GetInt64(3), revision = reader.GetString(4) });
    }

    public sealed record HardwareSettings(string? Mode, int Threads);

    private bool Administrator() => access.Current(User) is { } user && ViewerAccess.IsAdmin(user);

    [HttpPost("harrier/hardware"), Authorize(Policy = "RequiresElevation"), RequestSizeLimit(1024)]
    public IActionResult Hardware([FromBody] HardwareSettings settings)
    {
        if (!Administrator()) return Forbid();
        return store.SetHardware(settings.Mode, settings.Threads) ? NoContent() : BadRequest();
    }

    [HttpPost("harrier/probe"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Probe()
    {
        if (!Administrator()) return Forbid();
        return harrier.RequestProbe() ? Accepted() : Conflict();
    }

    [HttpPost("harrier/cuda"), Authorize(Policy = "RequiresElevation")]
    public IActionResult InstallCuda()
    {
        if (!Administrator()) return Forbid();
        return cuda.Request() ? Accepted() : Conflict();
    }

    [HttpPost("harrier/cuda/cancel"), Authorize(Policy = "RequiresElevation")]
    public IActionResult CancelCuda()
    {
        if (!Administrator()) return Forbid();
        return cuda.Cancel() ? NoContent() : Conflict();
    }

    [HttpPost("harrier/update"), Authorize(Policy = "RequiresElevation")]
    public IActionResult UpdateHarrier()
    {
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        return harrier.RequestUpdate() ? Accepted() : Conflict();
    }

    [HttpPost("harrier/cancel"), Authorize(Policy = "RequiresElevation")]
    public IActionResult CancelHarrier()
    {
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        return harrier.CancelUpdate() ? NoContent() : Conflict();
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
