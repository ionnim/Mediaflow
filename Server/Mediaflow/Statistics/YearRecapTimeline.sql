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
), watches AS (
  SELECT day,coalesce(sum(min(b,day+86400000)-max(a,day)) FILTER(WHERE confirmed=1),0) active_ms,
             coalesce(sum(min(b,day+86400000)-max(a,day)) FILTER(WHERE confirmed=0),0) unknown_ms
  FROM days LEFT JOIN spans ON a<day+86400000 AND b>day GROUP BY day
), coverage AS (
  SELECT day,coalesce(sum(min(b,day+86400000)-max(a,day)),0) covered_ms
  FROM days LEFT JOIN mf_year_collection ON a<day+86400000 AND b>day GROUP BY day
)
SELECT CAST(strftime('%m',day/1000,'unixepoch') AS INTEGER) month,
       sum(active_ms) activeMs,count(*) FILTER(WHERE active_ms>0) activeDays,
       sum(unknown_ms) unknownMs,sum(covered_ms) coveredMs
FROM watches JOIN coverage USING(day) GROUP BY month ORDER BY month
