SELECT count(*) sessions,
       count(h.duration_ms) FILTER(WHERE h.stopped_raw IS NOT NULL AND h.duration_ms>=0) sessionsWithDuration,
       sum(h.duration_ms) FILTER(WHERE h.stopped_raw IS NOT NULL AND h.duration_ms>=0) reportedWatchMs,
       count(DISTINCT h.item) FILTER(WHERE m.kind='movie') movies,
       count(DISTINCT h.item) FILTER(WHERE m.kind='episode') episodes
FROM mf_import_playback h JOIN mf_visible v ON h.item=v.item JOIN mf_year_media m ON h.item=m.item
WHERE h.source='tracearr' AND h.origin_server=$origin AND h.viewer=$personal
  AND h.started_utc_ms >= $yearStart AND h.started_utc_ms < $until
HAVING count(*) > 0
