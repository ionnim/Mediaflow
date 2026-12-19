using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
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
