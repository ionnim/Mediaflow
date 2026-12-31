WITH RECURSIVE intervals AS (
  SELECT a,b,1 confirmed FROM mf_pa_active JOIN mf_year_media USING(item)
  UNION ALL
  SELECT max(i.start,$from),min(i.finish,$until),0
  FROM mf_intervals i JOIN mf_sessions s ON s.id=i.session JOIN mf_year_media m ON m.item=s.item
  WHERE s.viewer=$personal AND i.finish>$from AND i.start<$until AND i.finish>i.start
    AND (i.kind='unknown' OR (i.kind='active' AND (i.position_start IS NULL OR i.position_end IS NULL OR i.event IN mf_invalid_intervals)))
), preceding AS (
  SELECT a,b,confirmed,max(b) OVER (PARTITION BY confirmed ORDER BY a,b
        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM intervals WHERE a<b
), spans AS (
  SELECT max(a,coalesce(prev,a)) a,b,confirmed FROM preceding WHERE prev IS NULL OR prev<b
), all_spans AS (
  SELECT a,b,confirmed AS kind FROM spans
  UNION ALL SELECT a,b,2 FROM mf_year_collection
), split(day,finish,a,b,kind) AS (
  -- Find the first bucket via the primary key. Recurse only across crossed local midnights.
  SELECT d.start,d.finish,s.a,s.b,s.kind FROM all_spans s JOIN mf_year_dates d
    ON d.start=(SELECT max(start) FROM mf_year_dates WHERE start<=s.a)
  UNION ALL
  SELECT d.start,d.finish,d.start,s.b,s.kind FROM split s JOIN mf_year_dates d
    ON d.start=s.finish WHERE s.finish<s.b
), totals AS (
  SELECT day,sum(min(b,finish)-a) FILTER(WHERE kind=1) active_ms,
             sum(min(b,finish)-a) FILTER(WHERE kind=0) unknown_ms,
             sum(min(b,finish)-a) FILTER(WHERE kind=2) covered_ms
  FROM split GROUP BY day
)
SELECT d.ordinal,d.month,d.start,d.finish,coalesce(active_ms,0) active_ms,
       coalesce(unknown_ms,0) unknown_ms,coalesce(covered_ms,0) covered_ms
FROM mf_year_dates d LEFT JOIN totals ON totals.day=d.start
