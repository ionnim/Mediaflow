-- Keep the time totals inside the server. Use the same deduplicated archive as combined history.
WITH played AS (
  SELECT s.item, min(i.finish,$until) - max(i.start,$from) AS elapsed
  FROM mf_intervals i JOIN mf_sessions s ON s.id=i.session
  WHERE i.finish>$from AND i.start<$until AND i.finish>i.start AND i.kind='active'
    AND i.position_start IS NOT NULL AND i.position_end IS NOT NULL
  UNION ALL
  SELECT h.item,h.duration_ms FROM mf_import_playback h
  WHERE h.origin_server=$origin AND h.started_utc_ms >= $from AND h.started_utc_ms < $until
    AND h.duration_ms>0
)
SELECT item,sum(elapsed) FROM played GROUP BY item;
