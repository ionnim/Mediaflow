DROP TABLE IF EXISTS temp.mf_history_segments;
CREATE TEMP TABLE mf_history_segments AS
WITH pairs AS (
  SELECT s.id,s.transport,s.item,a.id before_id,b.id after_id,
         p.state previous_state,s.source,s.started-p.last_seen gap,
         a.kind previous_kind,b.kind,a.paused was_paused,b.paused,
         CASE WHEN a.id NOT IN mf_history_conflicts THEN a.position_ms END previous_position,
         CASE WHEN b.id NOT IN mf_history_conflicts THEN b.position_ms END position,
         CASE WHEN a.kind='poll' AND a.paused=1 AND b.paused=0 THEN
           (SELECT e.position_ms FROM mf_sessions x JOIN mf_events e ON e.session=x.id
            WHERE x.transport=s.transport AND x.item=s.item AND x.viewer=s.viewer AND x.id<p.id
              AND x.last_seen>=s.started-315000 AND e.position_ms IS NOT NULL AND e.id NOT IN mf_history_conflicts
            ORDER BY x.id DESC,e.id DESC LIMIT 1)
         END held_position,
         a.source_id IS b.source_id COLLATE NOCASE same_source,a.source_id IS NOT NULL known_source,
         a.source_id IS NULL OR b.source_id IS NULL OR a.source_id=b.source_id COLLATE NOCASE
            OR a.id IN mf_history_conflicts OR b.id IN mf_history_conflicts compatible_source,
         a.runtime_ms IS NULL OR b.runtime_ms IS NULL OR a.runtime_ms=b.runtime_ms compatible_runtime,
         s.play_key=p.play_key same_key,s.play_key IS NULL OR p.play_key IS NULL missing_key,
         s.play_key IS NULL OR s.play_key=coalesce(p.play_key,
           (SELECT x.play_key FROM mf_sessions x WHERE x.transport=s.transport AND x.item=s.item
             AND x.id<p.id AND x.play_key IS NOT NULL ORDER BY x.id DESC LIMIT 1),s.play_key) compatible_key,
         p.id=(SELECT max(x.id) FROM mf_sessions x WHERE x.transport=s.transport AND x.id<s.id) adjacent
  FROM mf_sessions s JOIN mf_visible items ON items.item=s.item
  LEFT JOIN mf_sessions p ON p.id=(
    SELECT max(x.id) FROM mf_sessions x WHERE x.transport=s.transport AND x.item=s.item AND x.id<s.id)
    AND p.state IN ('signalLost','replaced','restart','writeGap') AND coalesce(p.reported_complete,0)=0
    AND p.last_seen >= $from AND s.started>=p.last_seen
    AND p.viewer=s.viewer AND p.client IS s.client AND p.device_type IS s.device_type
    AND NOT EXISTS (SELECT 1 FROM mf_sessions x WHERE x.transport=s.transport
                    AND x.id>p.id AND x.id<s.id AND x.viewer!=s.viewer)
  LEFT JOIN mf_events a ON a.id=(SELECT max(id) FROM mf_events WHERE session=p.id)
  LEFT JOIN mf_events b ON b.id=CASE WHEN a.id IS NOT NULL THEN (SELECT min(id) FROM mf_events WHERE session=s.id) END
  WHERE s.last_seen >= $from AND s.started < $until
    AND ($personal IS NULL OR s.viewer=$personal)
    AND $from<$until
    AND (EXISTS (SELECT 1 FROM mf_events e WHERE e.session=s.id AND e.stamp >= $from AND e.stamp < $until)
         OR EXISTS (SELECT 1 FROM mf_intervals i WHERE i.session=s.id AND i.start<$until AND i.finish>$from
                     AND (i.kind='paused' OR (i.kind='active' AND i.position_start IS NOT NULL
                         AND i.position_end IS NOT NULL AND i.event NOT IN mf_invalid_intervals))))
), links AS (
  SELECT id,transport,item,before_id,after_id,
    CASE
      WHEN before_id IS NULL OR after_id IS NULL OR NOT compatible_runtime OR NOT compatible_source THEN id
      -- A Stop closes a player even if the next Start immediately reuses its
      -- key and position. An explicit new Start is never a pause heartbeat.
      WHEN previous_kind='stop' OR source='jellyfin.start' THEN id
      -- A pause is a state of the player. A resume can arrive hours later,
      -- after a seek or after the playhead has already advanced. A stable key
      -- establishes identity, not watch time. Time needs independent evidence.
      WHEN source IN ('jellyfin.progress','jellyfin.poll') AND (was_paused OR paused)
        AND same_key THEN NULL
      WHEN previous_state='writeGap' THEN id
      -- Some clients omit the key. An unchanged held frame or a resume on
      -- that frame can cross a long sleep, but not a conflicting playback.
      WHEN previous_state IN ('replaced','signalLost') AND source='jellyfin.progress'
        AND was_paused AND compatible_key AND known_source AND same_source
        AND previous_position>0 AND abs(position-previous_position)<=2000 THEN NULL
      WHEN gap>315000 THEN id
      -- A short discontinuity on the same player may be a seek or a speed
      -- change. A poll has no position. Neither proves elapsed watch time.
      WHEN previous_state IN ('replaced','signalLost') AND source IN ('jellyfin.progress','jellyfin.poll')
        AND gap<=120000 AND (same_key OR (compatible_key AND (previous_kind='poll' OR kind='poll')
          AND known_source AND same_source))
        AND (position IS NULL OR position>1000 OR previous_position IS NULL OR previous_position<=1000) THEN NULL
      -- A client can omit or rotate its key on Pause/Unpause. Join progress
      -- across this edge only on the same player and edition. A poll carries
      -- no playhead, so check the last held position for a reissued key.
      WHEN previous_state IN ('replaced','signalLost') AND source IN ('jellyfin.progress','jellyfin.poll')
        AND (was_paused OR paused) AND (
          (missing_key AND compatible_key AND (same_source OR previous_kind='poll' OR kind='poll'
            OR position IS NULL OR previous_position IS NULL))
          OR (previous_state='replaced' AND kind='progress' AND was_paused!=paused
              AND known_source AND same_source AND position>0
              AND position-coalesce(previous_position,held_position) BETWEEN -2000 AND gap+2000)
        ) THEN NULL
      -- Tabs can alternate A/B/C/A. Do not lose the original playback when the
      -- reports hold position, or when they advance at the rate of the clock.
      WHEN previous_state IN ('replaced','signalLost','restart')
        AND source IN ('jellyfin.progress','jellyfin.poll') AND compatible_key
        AND (same_key OR (known_source AND same_source) OR (was_paused AND paused AND position=previous_position))
        AND ((position=previous_position AND (was_paused OR paused OR position>1000))
          OR ((previous_kind='poll' OR kind='poll') AND (was_paused OR paused))
          OR (previous_state!='restart' AND was_paused=0 AND position>1000 AND position>previous_position
            AND abs(position-previous_position-gap)<=CASE WHEN same_key THEN 5000 ELSE 2000 END)) THEN NULL
      -- Weaker evidence requires uninterrupted use of the same transport.
      WHEN NOT adjacent OR NOT same_source THEN id
      WHEN previous_state='signalLost' AND source IN ('jellyfin.progress','jellyfin.poll') AND compatible_key
        AND (kind='poll' OR previous_kind='poll' OR position IS NULL OR previous_position IS NULL
          OR position>1000 OR previous_position<=1000)
        AND (same_key OR (known_source AND (kind='poll' OR previous_kind='poll' OR position>=previous_position)))
        AND (gap<=120000 OR (known_source AND position>previous_position
          AND abs(position-previous_position-gap)<=5000)) THEN NULL
      -- Progress with a rotating key.
      WHEN previous_state='replaced' AND known_source AND was_paused=0
        AND kind='progress'
        AND previous_position>=0 AND position>previous_position AND position>1000
        AND abs(position-previous_position-gap)<=2000 THEN NULL
      ELSE id END boundary
  FROM pairs
)
-- INTEGER affinity lets SQLite use mf_history_root for each card.
SELECT id session,CAST(max(boundary) OVER (PARTITION BY transport,item ORDER BY id) AS INTEGER) root,
       before_id,after_id FROM links;
CREATE INDEX temp.mf_history_root ON mf_history_segments(root,session);
CREATE UNIQUE INDEX temp.mf_history_segment_id ON mf_history_segments(session);
