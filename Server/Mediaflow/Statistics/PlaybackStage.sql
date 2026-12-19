DROP TABLE IF EXISTS temp.mf_pa_sessions;
DROP TABLE IF EXISTS temp.mf_pa_active;
CREATE TEMP TABLE mf_pa_sessions AS
  SELECT s.*, coalesce(v.view_id,s.id) view_id, v.series_id,v.season,v.episode,v.episode_end
  FROM mf_sessions s JOIN mf_visible ok ON ok.item=s.item
  LEFT JOIN mf_playback_views v ON v.session=s.id
  WHERE $from<$until AND s.last_seen >= $from AND s.started < $until AND ($personal IS NULL OR s.viewer=$personal)
    AND (EXISTS (SELECT 1 FROM mf_events e WHERE e.session=s.id AND e.stamp >= $from AND e.stamp < $until)
         OR EXISTS (SELECT 1 FROM mf_intervals i WHERE i.session=s.id AND i.start<$until AND i.finish>$from
                     AND (i.kind='paused' OR (i.kind='active' AND i.position_end IS NOT NULL))));
CREATE UNIQUE INDEX temp.mf_pa_session_id ON mf_pa_sessions(id);
CREATE TEMP TABLE mf_pa_active AS
  SELECT s.id session,s.viewer,s.item,s.view_id,i.event,max(i.start,$from) a,min(i.finish,$until) b,e.bitrate,
         e.source_id,e.runtime_ms,e.method,
         i.position_start + (max(i.start,$from)-i.start)*(i.position_end-i.position_start)/(i.finish-i.start) p,
         i.position_start + (min(i.finish,$until)-i.start)*(i.position_end-i.position_start)/(i.finish-i.start) q
  FROM mf_pa_sessions s JOIN mf_intervals i ON i.session=s.id JOIN mf_events e ON e.id=i.event
  WHERE i.kind='active' AND i.position_start IS NOT NULL AND i.position_end IS NOT NULL
    AND i.finish>$from AND i.start<$until AND i.finish>i.start;
CREATE INDEX temp.mf_pa_active_session ON mf_pa_active(session);
CREATE INDEX temp.mf_pa_active_event ON mf_pa_active(event);
