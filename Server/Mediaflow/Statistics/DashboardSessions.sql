DROP TABLE IF EXISTS temp.mf_dashboard_sessions;
CREATE TEMP TABLE mf_dashboard_sessions AS
WITH modes AS (
  SELECT s.id,
    CASE WHEN max(e.method='Transcode')=1 THEN 'Transcode'
         WHEN max(e.method='DirectStream')=1 THEN 'DirectStream'
         WHEN count(e.method)=count(*) AND min(e.method='DirectPlay')=1 THEN 'DirectPlay' END method
  FROM mf_pa_sessions s LEFT JOIN mf_events e ON e.session=s.id AND e.kind IN ('start','progress')
    AND ((e.stamp >= $from AND e.stamp < $until) OR EXISTS(SELECT 1 FROM mf_pa_active a WHERE a.event=e.id))
  GROUP BY s.id
)
SELECT s.viewer,s.item,s.client,0 imported,
       CASE WHEN s.source='jellyfin.start' AND s.started >= $from THEN s.started END started,
       (SELECT max(e.stamp) FROM mf_events e
        WHERE e.session=s.id AND e.stamp >= $from AND e.stamp < $until) last_activity,
       m.method,NULL video_decision,NULL reported_ms
FROM mf_pa_sessions s JOIN modes m ON m.id=s.id
UNION ALL
SELECT h.viewer,h.item,h.client,1,h.started_utc_ms,h.started_utc_ms,
       CASE WHEN h.source='playbackReporting' THEN
         CASE WHEN upper(h.method)='DIRECTPLAY' THEN 'DirectPlay'
              WHEN upper(h.method)='DIRECTSTREAM' THEN 'DirectStream'
              WHEN upper(h.method) LIKE 'TRANSCODE%' THEN 'Transcode' END
       END,
       CASE WHEN h.source='tracearr' THEN nullif(trim(h.method),'') END,
       CASE WHEN h.duration_ms >= 0 THEN h.duration_ms END
FROM mf_import_history h JOIN mf_visible v ON h.item=v.item
WHERE h.origin_server=$origin AND ($personal IS NULL OR h.viewer=$personal)
  AND ((h.started_utc_ms >= $from AND h.started_utc_ms < $until)
       OR ($undated AND h.started_utc_ms IS NULL));
