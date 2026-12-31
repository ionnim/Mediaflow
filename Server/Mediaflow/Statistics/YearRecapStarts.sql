-- Use the same duplicate suppression as YearRecapTracearr. A start is not a
-- completion or a duration. Keep the stream ordered to retain only one day's set.
WITH starts AS (
    SELECT h.item,h.started_utc_ms AS stamp,0 AS native
    FROM mf_import_playback h JOIN mf_year_media m ON m.item=h.item
    WHERE h.source='tracearr' AND h.origin_server=$origin AND h.viewer=$personal
      AND h.started_utc_ms >= $yearStart AND h.started_utc_ms < $until
    UNION ALL
    SELECT s.item,s.started AS stamp,1 AS native
    FROM mf_pa_sessions s JOIN mf_year_media m ON m.item=s.item JOIN mf_pa_active a ON a.session=s.id
    WHERE $includeNative AND s.viewer=$personal AND s.started >= $yearStart AND s.started < $until
    GROUP BY s.id
    HAVING sum(a.b-a.a) >= 1000
)
SELECT d.start,item,count(*),sum(native),min(stamp),sum(stamp<d.dawn OR stamp>=d.dusk),d.ordinal
FROM starts JOIN mf_year_dates d ON d.start=(SELECT max(start) FROM mf_year_dates WHERE start<=stamp)
GROUP BY d.start,item ORDER BY d.start,item
