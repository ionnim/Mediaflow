using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private const string DeliveryWindow = "stamp >= $from AND stamp < $until AND ($personal IS NULL OR viewer=$personal)";
    private const string DeliveryCandidates = "SELECT DISTINCT item FROM mf_delivery_receipts WHERE " + DeliveryWindow;
    private const string VisibleDeliveries = " FROM mf_delivery_receipts d JOIN mf_visible v ON v.item=d.item WHERE " + DeliveryWindow;
    private const string DeliveryMeasures = """
        count(*) eligibleRequests,count(measured_bytes) measuredRequests,sum(measured_bytes) measuredBytes,
        count(DISTINCT play_session) FILTER (WHERE measured_bytes IS NOT NULL) linkedPlaybackSessions,
        sum(measured_bytes) FILTER (WHERE play_session IS NULL) bytesWithoutPlaybackSession
        """;

    private static void AddMeasuredDelivery(SqliteConnection c, Dictionary<string, object?> stream,
        long start, long end, string? personal)
    {
        var counts = Rows(c, "SELECT " + DeliveryMeasures + VisibleDeliveries,
            ("from", start), ("until", end), ("personal", personal)).Single();
        stream["measuredBytes"] = counts["measuredBytes"];
        stream["deliveryMeter"] = new { source = "trustedProxyBody", enabled = DeliveryServices.Enabled,
            eligibleRequests = counts["eligibleRequests"], measuredRequests = counts["measuredRequests"] };
    }

    [HttpGet("self/delivery")]
    public IActionResult PersonalDelivery(long? from = null, long? until = null, long? before = null)
        => Deliveries(false, from, until, before, null);

    [HttpGet("admin/delivery"), Authorize(Policy = "RequiresElevation")]
    public IActionResult ServerDelivery(long? from = null, long? until = null, long? before = null, Guid? afterUser = null)
        => Deliveries(true, from, until, before, afterUser);

    private IActionResult Deliveries(bool admin, long? from, long? until, long? before, Guid? afterUser)
    {
        if (before is <= 0) return BadRequest();
        return Scoped(admin, from, until, DeliveryCandidates, (c, user, start, end, _) =>
        {
            (string, object?)[] args = [("from", start), ("until", end),
                ("personal", admin ? null : user.Id.ToString("N")), ("before", before ?? long.MaxValue),
                ("afterUser", afterUser?.ToString("N") ?? "")];
            var totals = Rows(c, "SELECT " + DeliveryMeasures + VisibleDeliveries, args).Single();
            var days = Rows(c, "SELECT strftime('%Y-%m-%d',stamp/1000,'unixepoch') utcDay," + DeliveryMeasures +
                VisibleDeliveries + " GROUP BY utcDay ORDER BY utcDay", args);
            var users = admin ? Rows(c, "SELECT viewer userId," + DeliveryMeasures + VisibleDeliveries +
                " AND viewer>$afterUser GROUP BY viewer ORDER BY viewer LIMIT 101", args) : null;
            object? nextUser = null;
            if (users?.Count == 101) { users.RemoveAt(100); nextUser = users[^1]["userId"]; }
            var rows = Rows(c, "SELECT " + (admin ? "viewer userId," : "") + """
                d.id requestId,d.item itemId,stamp originUtcMs,kind,play_session playbackSessionId,
                origin_status originStatus,downstream_status downstreamStatus,
                expected_body responseLength,range_start rangeStart,range_end rangeEnd,resource_bytes resourceBytes,
                measured_bytes transferredBytes,elapsed_ms proxyRequestMs,NULL deviceConfirmed,
                CASE WHEN measured_bytes IS NULL THEN 'request'
                     WHEN response_completed=0 OR (expected_body IS NOT NULL AND measured_bytes<>expected_body)
                        THEN 'partialTransfer'
                     WHEN response_completed IS NULL THEN 'measuredTransfer'
                     WHEN kind='download' AND resource_bytes=measured_bytes
                          AND (origin_status=200 OR (range_start=0 AND range_end=resource_bytes-1))
                        THEN 'fullFileSentByProxy'
                     WHEN origin_status=206 THEN 'rangeSentByProxy' ELSE 'responseSentByProxy' END stage
                """ + VisibleDeliveries + " AND d.id<$before ORDER BY d.id DESC LIMIT 101", args);
            object? next = null;
            if (rows.Count == 101) { rows.RemoveAt(100); next = rows[^1]["requestId"]; }
            return Ok(new { fromUtcMs = start, untilUtcMs = end, source = "trustedProxyBody",
                enabled = DeliveryServices.Enabled, bucket = "originResponseStartUtc", totals, days, users, nextUser,
                rows, nextBefore = next });
        });
    }
}
