-- Only the immediately preceding session of this transport may be continued.
-- A stopped, explicitly reported position on the same edition must be resumed.
SELECT v.view_id FROM mf_sessions s JOIN mf_playback_views v ON v.session=s.id
JOIN mf_events e ON e.id=(SELECT id FROM mf_events WHERE session=s.id ORDER BY id DESC LIMIT 1)
WHERE s.id=(SELECT id FROM mf_sessions WHERE transport=$transport AND id<$id ORDER BY id DESC LIMIT 1)
  AND s.state='stopped' AND s.viewer=$viewer AND s.item=$item
  AND s.last_seen BETWEEN $at-21600000 AND $at
  AND e.kind='stop' AND e.source_id=$source COLLATE NOCASE AND e.runtime_ms=$runtime
  AND $position>1000 AND $position<$runtime AND e.position_ms>1000 AND e.position_ms<0.9*$runtime
  AND abs(e.position_ms-$position)<=1000;
