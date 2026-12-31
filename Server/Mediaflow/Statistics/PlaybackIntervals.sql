-- Multiple tabs can share a Jellyfin transport. Keep raw session IDs independent
-- for live controls and build the per-title history only after access checks.
-- Older collectors could receive a Progress with the right item/key and pause
-- flag but a different tab's source and position. Only distrust an unresolved
-- source when it identifies another playback by this viewer on this connection.
DROP TABLE IF EXISTS temp.mf_history_conflicts;
CREATE TEMP TABLE mf_history_conflicts(event INTEGER PRIMARY KEY);
INSERT INTO mf_history_conflicts
SELECT e.id FROM mf_events e JOIN mf_sessions s ON s.id=e.session
WHERE e.kind IN ('progress','poll') AND e.runtime_ms IS NULL AND e.video IS NULL AND e.source_id IS NOT NULL
  AND e.source_id!=s.item AND s.last_seen>=$from AND s.started<$until
  AND ($personal IS NULL OR s.viewer=$personal)
  -- Check only the nearest fragments for that item. Both lookups use
  -- mf_transport_item_sequence even when the source has never been played.
  AND EXISTS (SELECT 1 FROM mf_sessions x NOT INDEXED WHERE x.id IN (
                (SELECT max(p.id) FROM mf_sessions p
                 WHERE p.transport=s.transport AND p.item=e.source_id AND p.id<s.id),
                (SELECT min(n.id) FROM mf_sessions n
                 WHERE n.transport=s.transport AND n.item=e.source_id AND n.id>s.id))
              AND x.viewer=s.viewer AND x.started<=e.stamp+315000 AND x.last_seen>=e.stamp-315000);

-- Each interval is attached to its opening event. If either endpoint belongs
-- to another tab its apparent advancement proves nothing about watched time.
DROP TABLE IF EXISTS temp.mf_invalid_intervals;
CREATE TEMP TABLE mf_invalid_intervals(event INTEGER PRIMARY KEY);
INSERT INTO mf_invalid_intervals SELECT event FROM mf_history_conflicts;
INSERT OR IGNORE INTO mf_invalid_intervals
SELECT previous FROM (
  SELECT (SELECT max(p.id) FROM mf_events p WHERE p.session=e.session AND p.id<e.id) previous
  FROM mf_history_conflicts c JOIN mf_events e ON e.id=c.event
) WHERE previous IS NOT NULL;
DROP VIEW IF EXISTS temp.mf_confirmed_intervals;
CREATE TEMP VIEW mf_confirmed_intervals AS
SELECT * FROM mf_intervals
WHERE kind='active' AND position_start IS NOT NULL AND position_end IS NOT NULL
  AND finish>start AND event NOT IN mf_invalid_intervals;
