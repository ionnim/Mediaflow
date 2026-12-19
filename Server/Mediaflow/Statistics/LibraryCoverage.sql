WITH episodes AS (
 SELECT i.series_id,sum(p.state='played') played,sum(p.state='started') started,count(*) n
 FROM mf_cat_current i JOIN mf_cat_progress p USING(item)
 WHERE i.kind='Episode' AND i.series_id IS NOT NULL GROUP BY i.series_id
), current_status AS (
 SELECT 'Movie' kind,CASE p.state WHEN 'played' THEN 'completed' WHEN 'started' THEN 'inProgress' ELSE 'notStarted' END status
 FROM mf_cat_current i JOIN mf_cat_progress p USING(item) WHERE i.kind='Movie'
 UNION ALL
 SELECT 'Series',CASE WHEN $capped=1 THEN 'unknown' WHEN played=n THEN 'completed'
  WHEN played+started>0 THEN 'inProgress' ELSE 'notStarted' END FROM episodes
), kinds(kind) AS (VALUES ('Movie'),('Series'))
SELECT k.kind,count(s.status) denominator,count(*) FILTER(WHERE s.status='completed') completed,
 count(*) FILTER(WHERE s.status='inProgress') inProgress,count(*) FILTER(WHERE s.status='notStarted') notStarted,
 count(*) FILTER(WHERE s.status='unknown') unknown
FROM kinds k LEFT JOIN current_status s ON s.kind=k.kind GROUP BY k.kind ORDER BY k.kind;
