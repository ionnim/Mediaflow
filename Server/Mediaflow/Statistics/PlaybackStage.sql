DROP TABLE IF EXISTS temp.mf_pa_sessions;
DROP TABLE IF EXISTS temp.mf_pa_active;
CREATE TEMP TABLE mf_pa_sessions AS
  -- One raw row per segment keeps event lookups indexed. Count only its
  -- player root as a session, and use that root's resumed view for coverage.
  SELECT s.*,g.root,coalesce(resumed.root,v.view_id,g.root) view_id,v.series_id,v.season,v.episode,v.episode_end
  FROM mf_history_segments g JOIN mf_sessions s ON s.id=g.session
  LEFT JOIN mf_playback_views v ON v.session=g.root
  -- A new player may explicitly resume the stopped tail of a fragmented one.
  LEFT JOIN mf_history_segments resumed ON resumed.session=v.view_id;
CREATE UNIQUE INDEX temp.mf_pa_session_id ON mf_pa_sessions(id);
CREATE TEMP TABLE mf_pa_active AS
  SELECT s.root session,s.viewer,s.item,s.view_id,i.event,max(i.start,$from) a,min(i.finish,$until) b,e.bitrate,
         e.source_id,e.runtime_ms,e.method,
         i.position_start + (max(i.start,$from)-i.start)*(i.position_end-i.position_start)/(i.finish-i.start) p,
         i.position_start + (min(i.finish,$until)-i.start)*(i.position_end-i.position_start)/(i.finish-i.start) q
  FROM mf_pa_sessions s JOIN mf_confirmed_intervals i ON i.session=s.id JOIN mf_events e ON e.id=i.event
  WHERE i.finish>$from AND i.start<$until;
CREATE INDEX temp.mf_pa_active_session ON mf_pa_active(session);
CREATE INDEX temp.mf_pa_active_event ON mf_pa_active(event);
