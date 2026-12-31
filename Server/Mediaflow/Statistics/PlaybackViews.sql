DROP TABLE IF EXISTS temp.mf_pa_views;
CREATE TEMP TABLE mf_pa_views AS
WITH ranges AS (
  SELECT *,max(q) OVER(PARTITION BY view_id,source_id COLLATE NOCASE,runtime_ms ORDER BY p,q,event
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
  FROM mf_pa_active
  WHERE source_id IS NOT NULL AND source_id<>'' AND runtime_ms>0 AND p>=0 AND q>p AND q<=runtime_ms
), editions AS (
  SELECT view_id,source_id,runtime_ms,sum(max(0,q-max(p,coalesce(prev,p)))) covered
  FROM ranges GROUP BY view_id,source_id COLLATE NOCASE,runtime_ms
), fractions AS (
  SELECT view_id,max(1.0*covered/runtime_ms) fraction FROM editions GROUP BY view_id
), consumed AS (
  SELECT view_id,sum(b-a) active_ms,sum((b-a)*bitrate/8000.0) estimated_bytes,
         sum(CASE WHEN bitrate IS NOT NULL THEN b-a ELSE 0 END) bitrate_ms
  FROM mf_pa_active GROUP BY view_id
), grouped AS (
  SELECT view_id,viewer,item,count(DISTINCT root) sessions,
         count(*) FILTER(WHERE id=root AND source='jellyfin.start' AND started >= $from) starts,
         count(*) FILTER(WHERE state='stopped' AND last_seen < $until) stops,
         min(started) first_seen,max(last_seen) last_seen,
         min(series_id) series_id,min(season) season,min(episode) episode,max(coalesce(episode_end,episode)) episode_end
  FROM mf_pa_sessions GROUP BY view_id,viewer,item
)
SELECT g.*,coalesce(c.active_ms,0) active_ms,c.estimated_bytes,coalesce(c.bitrate_ms,0) bitrate_ms,f.fraction,
       CASE WHEN f.fraction>=0.9 THEN 'completed' WHEN f.fraction>0 THEN 'partial'
            WHEN g.starts>0 AND c.active_ms IS NULL THEN 'startObserved' ELSE 'unknown' END outcome
FROM grouped g LEFT JOIN consumed c USING(view_id) LEFT JOIN fractions f USING(view_id);
