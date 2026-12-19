WITH clipped AS (
  SELECT s.viewer,max(start,$from) a,min(finish,$until) b
  FROM mf_intervals JOIN mf_sessions s ON s.id=session JOIN mf_visible v ON v.item=s.item
  JOIN mf_rank_users u ON u.viewer=s.viewer
  WHERE finish>$from AND start<$until AND kind='active' AND position_end IS NOT NULL
), previous AS (
  SELECT *,max(b) OVER (PARTITION BY viewer ORDER BY a,b ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM clipped
), durations AS (
  SELECT viewer,max(0,b-max(a,coalesce(prev,a))) elapsed FROM previous
  UNION ALL
  SELECT h.viewer,h.duration_ms FROM mf_import_playback h JOIN mf_visible v ON v.item=h.item
  JOIN mf_rank_users u ON u.viewer=h.viewer
  WHERE h.origin_server=$origin AND h.duration_ms>=0
    AND ((h.started_utc_ms >= $from AND h.started_utc_ms < $until) OR ($from=0 AND h.started_utc_ms IS NULL))
), totals AS (
  SELECT viewer,CAST(sum(elapsed)/60000 AS INTEGER) minutes FROM durations GROUP BY viewer
)
SELECT rank() OVER(ORDER BY minutes DESC) rank,minutes/60.0 hours,viewer=$viewer own
FROM totals ORDER BY minutes DESC,own DESC;
