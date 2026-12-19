WITH RECURSIVE days(day) AS (
  SELECT $yearStart
  UNION ALL SELECT day+86400000 FROM days WHERE day+86400000<$until
), intervals AS (
  SELECT a,b,1 confirmed FROM mf_pa_active JOIN mf_year_media USING(item)
  UNION ALL
  SELECT max(i.start,$from),min(i.finish,$until),0
  FROM mf_intervals i JOIN mf_sessions s ON s.id=i.session JOIN mf_year_media m ON m.item=s.item
  WHERE s.viewer=$personal AND i.finish>$from AND i.start<$until AND i.finish>i.start
    AND (i.kind='unknown' OR (i.kind='active' AND (i.position_start IS NULL OR i.position_end IS NULL)))
), preceding AS (
  SELECT a,b,confirmed,max(b) OVER (PARTITION BY confirmed ORDER BY a,b
        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM intervals WHERE a<b
), spans AS (
  SELECT max(a,coalesce(prev,a)) a,b,confirmed FROM preceding WHERE prev IS NULL OR prev<b
), all_spans AS (
  SELECT a,b,confirmed AS kind FROM spans
  UNION ALL SELECT a,b,2 FROM mf_year_collection
), split(day,a,b,kind) AS (
  -- Split only at crossed UTC midnights. Joining every day to every interval
  -- would revisit even a short playback heartbeat up to 366 times.
  SELECT a/86400000*86400000,a,b,kind FROM all_spans
  UNION ALL
  SELECT day+86400000,day+86400000,b,kind FROM split WHERE day+86400000<b
), totals AS (
  SELECT day,sum(min(b,day+86400000)-a) FILTER(WHERE kind=1) active_ms,
             sum(min(b,day+86400000)-a) FILTER(WHERE kind=0) unknown_ms,
             sum(min(b,day+86400000)-a) FILTER(WHERE kind=2) covered_ms
  FROM split GROUP BY day
)
SELECT CAST(strftime('%m',day/1000,'unixepoch') AS INTEGER) month,
       coalesce(sum(active_ms),0) activeMs,count(*) FILTER(WHERE active_ms>0) activeDays,
       coalesce(sum(unknown_ms),0) unknownMs,coalesce(sum(covered_ms),0) coveredMs
FROM days LEFT JOIN totals USING(day) GROUP BY month ORDER BY month
