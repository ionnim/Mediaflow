using System.Text.Json.Serialization;
using Jellyfin.Api.Extensions;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    [JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
    public sealed record DownloadCompletion(Guid CopyId, Guid ItemId, long CompletedUtcMs, long Bytes);

    [HttpPost("self/downloads/completed"), RequestSizeLimit(2048)]
    public IActionResult CompleteDownload([FromBody] DownloadCompletion input)
    {
        var viewer = access.Current(User);
        if (viewer == null || !viewer.HasPermission(PermissionKind.EnableContentDownloading)
            || !string.Equals(User.GetClient(), "Mediaflow", StringComparison.OrdinalIgnoreCase)) return Forbid();
        if (input.CopyId == Guid.Empty || input.ItemId == Guid.Empty || input.Bytes <= 0 ||
            input.CompletedUtcMs <= 0 || input.CompletedUtcMs > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + 300_000)
            return BadRequest();
        if (!access.VisibleItems(viewer, [input.ItemId]).Any(item => item.Id == input.ItemId && item is Video))
            return NotFound();

        // A retry after a lost response must neither create a second card nor change an existing copy.
        // The authenticated viewer owns the key, even if another profile uses the same device.
        using var c = db.Open();
        using var tx = c.BeginTransaction();
        (string, object?)[] args = [("viewer", viewer.Id.ToString("N")), ("copy", input.CopyId.ToString("N")),
            ("item", input.ItemId.ToString("N")), ("stamp", input.CompletedUtcMs), ("bytes", input.Bytes)];
        tx.Execute("""
            INSERT INTO mf_completed_downloads(viewer,copy,item,stamp,bytes) VALUES($viewer,$copy,$item,$stamp,$bytes)
            ON CONFLICT(viewer,copy) DO NOTHING
            """, args);
        using var match = tx.Command("""
            SELECT 1 FROM mf_completed_downloads
            WHERE viewer=$viewer AND copy=$copy AND item=$item AND stamp=$stamp AND bytes=$bytes
            """, args);
        if (match.ExecuteScalar() == null) return Conflict();
        tx.Commit();
        return NoContent();
    }

    [HttpGet("admin/downloads/completed"), Authorize(Policy = "RequiresElevation")]
    public IActionResult CompletedDownloads(long? from = null, long? until = null,
        long? beforeStamp = null, long? beforeId = null)
    {
        if ((beforeStamp == null) != (beforeId == null) || beforeStamp is <= 0 || beforeId is <= 0)
            return BadRequest();
        return Scoped(true, from ?? 0, until,
            "SELECT DISTINCT item FROM mf_completed_downloads WHERE stamp >= $from AND stamp < $until",
            (c, _, start, end, _) =>
            {
                var rows = Rows(c, """
                    SELECT d.id,d.stamp,d.viewer userId,d.item itemId,'Mediaflow' client,
                        NULL device,NULL requestCount,d.bytes deliveredBytes
                    FROM mf_completed_downloads d JOIN mf_visible v ON v.item=d.item
                    WHERE d.stamp >= $from AND d.stamp < $until AND (d.stamp,d.id)<($stamp,$id)
                    ORDER BY d.stamp DESC,d.id DESC LIMIT 101
                    """, ("from", start), ("until", end), ("stamp", beforeStamp ?? end), ("id", beforeId ?? long.MaxValue));
                var hasMore = rows.Count == 101;
                if (hasMore) rows.RemoveAt(100);
                foreach (var row in rows)
                    row["title"] = libraryManager.GetItemById(Guid.Parse((string)row["itemId"]!))?.Name;
                var next = hasMore ? new { stamp = rows[^1]["stamp"], id = rows[^1]["id"] } : null;
                return Ok(new { rows, next });
            });
    }

    private const string DownloadHistoryCandidates = """
        SELECT item FROM mf_downloads WHERE stamp<$until
        UNION SELECT item FROM mf_import_tracearr_download WHERE origin_server=$origin AND first_seen<$until
        """;

    [HttpGet("admin/downloads/history"), Authorize(Policy = "RequiresElevation")]
    public IActionResult DownloadHistory(long? beforeStamp = null, long? beforeId = null)
    {
        if ((beforeStamp == null) != (beforeId == null) || beforeStamp is < 0 || beforeId == 0) return BadRequest();
        return Scoped(true, 0, null, DownloadHistoryCandidates, (c, _, _, end, _) =>
        {
            var rows = Rows(c, """
                WITH downloads(id,stamp,viewer,item,details) AS (
                    SELECT d.id,d.stamp,d.viewer,d.item,
                        (SELECT h.facts FROM mf_import_tracearr_download h
                         WHERE h.origin_server=$origin AND h.first_seen=d.stamp AND h.item=d.item AND h.viewer=d.viewer
                         ORDER BY h.last_seen DESC LIMIT 1)
                    FROM mf_downloads d JOIN mf_visible v ON v.item=d.item
                    WHERE d.stamp<$until
                    UNION ALL
                    SELECT -d.rowid,d.first_seen,d.viewer,d.item,d.facts
                    FROM mf_import_tracearr_download d JOIN mf_visible v ON v.item=d.item
                    WHERE d.origin_server=$origin AND d.first_seen<$until AND NOT EXISTS (
                        SELECT 1 FROM mf_downloads n WHERE n.stamp=d.first_seen AND n.item=d.item AND n.viewer=d.viewer
                    )
                )
                SELECT id,stamp,viewer userId,item itemId,
                  coalesce(json_extract(details,'$.app'),json_extract(details,'$.product'),json_extract(details,'$.platform')) client,
                  json_extract(details,'$.device') device,json_extract(details,'$.request_count') requestCount,
                  json_extract(details,'$.delivered_bytes') deliveredBytes
                FROM downloads WHERE ($stamp IS NULL OR (stamp,id)<($stamp,$id))
                ORDER BY stamp DESC,id DESC LIMIT 101
                """, ("until", end), ("origin", Path.GetFileName(db.DirectoryPath)), ("stamp", beforeStamp), ("id", beforeId));
            var hasMore = rows.Count == 101;
            if (hasMore) rows.RemoveAt(100);
            foreach (var row in rows)
                row["title"] = libraryManager.GetItemById(Guid.Parse((string)row["itemId"]!))?.Name;
            var next = hasMore ? new { stamp = rows[^1]["stamp"], id = rows[^1]["id"] } : null;
            return Ok(new { rows, next });
        });
    }
}
