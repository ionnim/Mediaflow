DROP TABLE IF EXISTS temp.mf_dashboard_traffic;
CREATE TEMP TABLE mf_dashboard_traffic AS
WITH pieces AS (
  -- The collector bounds intervals to 30 seconds; each crosses at most one midnight.
  SELECT viewer,session,bitrate,a,min(b,(a/86400000+1)*86400000) b FROM mf_pa_active
  UNION ALL
  SELECT viewer,session,bitrate,(a/86400000+1)*86400000,b FROM mf_pa_active
    WHERE b>(a/86400000+1)*86400000
)
SELECT viewer,a stamp,session,b-a active_ms,CASE WHEN bitrate>0 THEN bitrate END bitrate,
       NULL measured_bytes,0 eligible,NULL tracearr_estimated_bytes,0 tracearr_session,NULL reported_ms,NULL reported_bitrate
FROM pieces
UNION ALL
SELECT d.viewer,d.stamp,NULL,0,NULL,d.measured_bytes,1,NULL,0,NULL,NULL
FROM mf_delivery_receipts d JOIN mf_visible v ON d.item=v.item
WHERE d.stamp >= $from AND d.stamp < $until AND ($personal IS NULL OR d.viewer=$personal)
UNION ALL
-- A Tracearr row has a session total and belongs to the UTC bucket of its start.
SELECT h.viewer,h.started_utc_ms,-h.archive_id,0,NULL,NULL,0,
       CASE WHEN h.duration_ms >= 0 THEN h.duration_ms * (h.bitrate_kbps / 8.0) END,1,
       h.duration_ms,h.bitrate_kbps*1000
FROM mf_import_playback h JOIN mf_visible v ON h.item=v.item
WHERE h.source='tracearr' AND h.origin_server=$origin AND ($personal IS NULL OR h.viewer=$personal)
  AND ((h.started_utc_ms >= $from AND h.started_utc_ms < $until) OR ($from=0 AND h.started_utc_ms IS NULL));
