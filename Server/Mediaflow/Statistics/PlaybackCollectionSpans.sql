WITH clipped AS (
  SELECT max(started,$from,coalesce((SELECT deleted_before FROM mf_retention WHERE id=1),0)) a,
         min(observed_until,$until) b FROM mf_collection_windows
  WHERE started<$until AND observed_until>$from
), previous AS (
  SELECT a,b,max(b) OVER (ORDER BY a,b ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM clipped WHERE a<b
), grouped AS (
  SELECT a,b,sum(CASE WHEN prev>=a THEN 0 ELSE 1 END) OVER (ORDER BY a,b) span
  FROM previous
), collection_spans AS (
  SELECT min(a) a,max(b) b FROM grouped GROUP BY span
)
