WITH clipped AS (
  SELECT viewer,max(start,$from) a,min(finish,$until) b
  FROM mf_intervals JOIN mf_sessions s ON s.id=session JOIN mf_visible v ON v.item=s.item
  WHERE finish>$from AND start<$until AND kind='active' AND position_end IS NOT NULL
), previous AS (
  SELECT *,max(b) OVER (PARTITION BY viewer ORDER BY a,b ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM clipped
), totals AS (
  SELECT viewer, CAST(sum(max(0,b-max(a,coalesce(prev,a))))/60000 AS INTEGER) minutes FROM previous GROUP BY viewer
)
SELECT rank() OVER(ORDER BY minutes DESC) rank,minutes/60.0 hours,viewer=$viewer own
FROM totals ORDER BY minutes DESC,own DESC;
