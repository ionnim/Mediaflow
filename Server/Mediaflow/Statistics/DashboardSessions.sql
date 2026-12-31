DROP TABLE IF EXISTS temp.mf_dashboard_sessions;
CREATE TEMP TABLE mf_dashboard_sessions AS
WITH modes AS (
  SELECT s.root id,max(s.id) latest,
    CASE WHEN max(e.method='Transcode')=1 THEN 'Transcode'
         WHEN max(e.method='DirectStream')=1 THEN 'DirectStream'
         WHEN count(e.method)=count(e.id) AND min(e.method='DirectPlay')=1 THEN 'DirectPlay' END method
  FROM mf_pa_sessions s LEFT JOIN mf_events e ON e.session=s.id AND e.kind IN ('start','progress') AND e.id NOT IN mf_history_conflicts
    AND ((e.stamp >= $from AND e.stamp < $until) OR EXISTS(SELECT 1 FROM mf_pa_active a WHERE a.event=e.id))
  GROUP BY s.root
)
SELECT s.viewer,s.item,s.client,0 imported,
       CASE WHEN s.source='jellyfin.start' AND s.started >= $from THEN s.started END started,
       (SELECT max(e.stamp) FROM mf_events e
        WHERE e.session=m.latest AND e.stamp >= $from AND e.stamp < $until) last_activity,
       m.method,NULL video_decision,NULL reported_ms,
       (SELECT CAST(d.source_height AS TEXT) FROM mf_history_segments g JOIN mf_events e ON e.session=g.session
        JOIN mf_playback_details d ON d.event=e.id
        WHERE g.root=s.id AND e.stamp<$until AND d.source_height>0 AND e.id NOT IN mf_history_conflicts
        ORDER BY g.session DESC,e.id DESC LIMIT 1) quality
FROM mf_pa_sessions s JOIN modes m ON m.id=s.id
UNION ALL
SELECT h.viewer,h.item,h.client,1,h.started_utc_ms,h.last_seen_utc_ms,
       h.method,CASE WHEN h.source='tracearr' THEN nullif(trim(h.video_decision),'') END,
       CASE WHEN h.duration_ms >= 0 THEN h.duration_ms END,CAST(h.quality AS TEXT)
FROM mf_import_playback h JOIN mf_visible v ON h.item=v.item
WHERE h.origin_server=$origin AND ($personal IS NULL OR h.viewer=$personal)
  AND ((h.started_utc_ms >= $from AND h.started_utc_ms < $until)
       OR ($undated AND h.started_utc_ms IS NULL));
