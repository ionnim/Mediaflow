WITH activity AS (
 SELECT i.item,count(s.id) sessions FROM mf_cat_current i
 LEFT JOIN mf_sessions s ON s.item=i.item AND s.started>=$from AND s.started<$until
    AND ($viewer IS NULL OR s.viewer=$viewer) AND s.source='jellyfin.start' GROUP BY i.item
), denominator AS (SELECT count(*) items,coalesce(sum(sessions),0) sessions FROM activity)
SELECT g.genre,count(*) catalogItems,1.0*count(*)/NULLIF(d.items,0) catalogFraction,
 sum(a.sessions) observedStarts,1.0*sum(a.sessions)/NULLIF(d.sessions,0) observedStartFraction
FROM mf_catalog_genres g JOIN activity a ON a.item=g.item CROSS JOIN denominator d WHERE g.snapshot=$snapshot
GROUP BY g.genre ORDER BY catalogItems DESC,g.genre LIMIT 101;
