WITH completed AS (
  SELECT v.item,first_seen,max(last_seen) OVER(PARTITION BY v.item ORDER BY first_seen,last_seen,view_id
    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) previous_end
  FROM mf_pa_views v JOIN mf_year_media m USING(item)
  WHERE m.kind='movie' AND outcome='completed' AND starts>0 AND first_seen >= $from
)
SELECT item,count(*) viewings FROM completed WHERE previous_end IS NULL OR first_seen>=previous_end
GROUP BY item HAVING count(*)>=2 ORDER BY viewings DESC,item LIMIT 1
