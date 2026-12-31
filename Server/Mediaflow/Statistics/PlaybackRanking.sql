WITH spans AS (
  SELECT viewer,item,a,b,max(b) OVER(PARTITION BY viewer ORDER BY a,b,event
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev FROM mf_pa_active
), personal_time AS (
  SELECT viewer,sum(max(0,b-max(a,coalesce(prev,a)))) elapsed FROM spans GROUP BY viewer
), session_modes AS (
  SELECT s.root id,s.viewer,s.item,
    CASE WHEN max(e.method='Transcode')=1 THEN 'Transcode' WHEN max(e.method='DirectStream')=1 THEN 'DirectStream'
         WHEN count(e.method)=count(e.id) AND min(e.method='DirectPlay')=1 THEN 'DirectPlay' ELSE 'unknown' END mode
  FROM mf_pa_sessions s LEFT JOIN mf_events e ON e.session=s.id AND e.kind IN ('start','progress') AND e.id NOT IN mf_history_conflicts
    AND ((e.stamp >= $from AND e.stamp < $until) OR EXISTS(SELECT 1 FROM mf_pa_active a WHERE a.event=e.id))
  GROUP BY s.root
), modes AS (
  SELECT CASE WHEN $byUser THEN viewer ELSE item END subject,
         count(*) FILTER(WHERE mode='DirectPlay')*1.0/count(*) directPlayFraction,
         count(*) FILTER(WHERE mode='Transcode')*1.0/count(*) transcodeFraction
  FROM session_modes GROUP BY subject
), sums AS (
  SELECT CASE WHEN $byUser THEN viewer ELSE item END subject,count(*) observedViews,
    sum(starts) sessionStarts,sum(sessions) sessions,count(DISTINCT viewer) uniqueViewers,
    sum(active_ms) activeStreamMs,cast(sum(estimated_bytes) AS INTEGER) estimatedBytes,sum(bitrate_ms) bitrateCoveredMs,
    count(*) FILTER(WHERE outcome='completed') completed,
    count(*) FILTER(WHERE outcome='partial') partial,count(*) FILTER(WHERE outcome='startObserved') startOnly,
    count(*) FILTER(WHERE outcome='unknown') unknown
  FROM mf_pa_views GROUP BY subject
), last_observed AS (
  SELECT CASE WHEN $byUser THEN s.viewer ELSE s.item END subject,max(e.stamp) lastObservedUtcMs
  FROM mf_pa_sessions s JOIN mf_events e ON e.session=s.id
  WHERE e.stamp >= $from AND e.stamp < $until GROUP BY subject
)
SELECT s.*,n.name name,m.directPlayFraction,m.transcodeFraction,l.lastObservedUtcMs,
       s.completed*1.0/nullif(s.partial+s.completed,0) completionFractionAmongMeasured,
       CASE WHEN $byUser THEN coalesce(p.elapsed,0) END activeProfileMs
FROM sums s JOIN mf_pa_names n ON n.id=s.subject JOIN modes m ON m.subject=s.subject
LEFT JOIN personal_time p ON $byUser AND p.viewer=s.subject LEFT JOIN last_observed l ON l.subject=s.subject
WHERE instr(mf_analytics_fold(n.name),$search)>0 OR $search=''
