-- Limit Jellyfin visibility checks to titles that can contribute to the board.
-- Keep zero-duration entries: the board includes participants at zero minutes.
SELECT s.item FROM mf_sessions s
WHERE s.last_seen >= $from AND s.started < $until
  AND EXISTS (
    SELECT 1 FROM mf_intervals i
    WHERE i.session=s.id AND i.start<$until AND i.finish>$from
      AND i.kind='active' AND i.position_end IS NOT NULL
  )
UNION
SELECT item FROM mf_import_history
WHERE $includeImported AND origin_server=$origin AND duration_ms>=0
  AND ((started_utc_ms >= $from AND started_utc_ms < $until) OR ($from=0 AND started_utc_ms IS NULL))
