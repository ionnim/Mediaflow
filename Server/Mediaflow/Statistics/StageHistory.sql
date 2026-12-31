-- Multiple tabs can share a Jellyfin transport. Keep raw session IDs independent
-- for live controls and build the per-title history only after access checks.
-- Older collectors could receive a Progress with the right item/key and pause
-- flag but a different tab's source and position. Only distrust an unresolved
-- source when it identifies another playback by this viewer on this connection.
DROP TABLE IF EXISTS temp.mf_history_conflicts;
CREATE TEMP TABLE mf_history_conflicts(event INTEGER PRIMARY KEY);
INSERT INTO mf_history_conflicts
SELECT e.id FROM mf_events e JOIN mf_sessions s ON s.id=e.session
JOIN mf_history_items items ON items.item=s.item
WHERE e.kind IN ('progress','poll') AND e.runtime_ms IS NULL AND e.video IS NULL AND e.source_id IS NOT NULL
  AND e.source_id!=s.item AND s.last_seen>=$from AND s.started<$until
  AND ($personal IS NULL OR s.viewer=$personal)
  AND ($filterViewer IS NULL OR s.viewer=$filterViewer)
  -- Check only the nearest fragments for that item. Both lookups use
  -- mf_transport_item_sequence even when the source has never been played.
  AND EXISTS (SELECT 1 FROM mf_sessions x NOT INDEXED WHERE x.id IN (
                (SELECT max(p.id) FROM mf_sessions p
                 WHERE p.transport=s.transport AND p.item=e.source_id AND p.id<s.id),
                (SELECT min(n.id) FROM mf_sessions n
                 WHERE n.transport=s.transport AND n.item=e.source_id AND n.id>s.id))
              AND x.viewer=s.viewer AND x.started<=e.stamp+315000 AND x.last_seen>=e.stamp-315000);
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
  FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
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
    AND ($filterViewer IS NULL OR s.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(s.client)=$filterClient)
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
CREATE TEMP TABLE mf_history_page AS
WITH cards AS (
  SELECT root,max(session) latest FROM mf_history_segments GROUP BY root
), uncertain AS (
  -- A gap contributes only to a separately labelled estimate. A poll has no
  -- client-reported position, and is never a substitute for one.
  SELECT g.root,i.event before_id,
         (SELECT min(id) FROM mf_events WHERE session=g.session AND id>i.event) after_id
  FROM mf_history_segments g JOIN mf_intervals i ON i.session=g.session
  WHERE i.kind='unknown' AND i.finish>$from AND i.start<$until
  UNION ALL
  SELECT root,before_id,after_id FROM mf_history_segments WHERE session!=root
), estimates AS (
  SELECT u.root,sum(min(b.stamp,$until)-max(a.stamp,$from)) extra_ms
  FROM uncertain u JOIN mf_events a ON a.id=u.before_id JOIN mf_events b ON b.id=u.after_id
  WHERE a.kind IN ('start','progress') AND a.paused=0 AND b.kind!='poll'
    AND a.id NOT IN mf_history_conflicts AND b.id NOT IN mf_history_conflicts
    AND a.source_id IS NOT NULL AND a.source_id=b.source_id COLLATE NOCASE
    AND (a.runtime_ms IS NULL OR b.runtime_ms IS NULL OR a.runtime_ms=b.runtime_ms)
    AND b.stamp>$from AND a.stamp<$until AND b.stamp-a.stamp BETWEEN 1000 AND 315000
    AND a.position_ms>=0 AND b.position_ms>a.position_ms
    AND (coalesce(b.runtime_ms,a.runtime_ms,0)<=0 OR b.position_ms<=coalesce(b.runtime_ms,a.runtime_ms))
    AND abs(b.position_ms-a.position_ms-(b.stamp-a.stamp))<=max(250,min(5000,(b.stamp-a.stamp)*0.1))
  GROUP BY u.root
), observations AS (
  SELECT first.id,s.viewer,u.name user_name,s.item,items.title,items.item_type,mf_stats_fold(items.title) title_sort,
         s.client,s.device_type device,coalesce(detail.method,CASE WHEN ev.id NOT IN mf_history_conflicts THEN ev.method END) method,first.started,
         CASE WHEN s.state NOT IN ('playing','paused','observed') AND s.last_seen<$until THEN s.last_seen END ended,
         detail.position_ms,
         coalesce(detail.runtime_ms,ev.runtime_ms,CASE WHEN first.id!=s.id THEN
           (SELECT e.runtime_ms FROM mf_history_segments g JOIN mf_events e ON e.session=g.session
            WHERE g.root=c.root AND e.stamp<$until AND e.runtime_ms>0
            ORDER BY g.session DESC,e.id DESC LIMIT 1) END) runtime_ms,
         first.id!=s.id OR s.state!='stopped' OR s.source!='jellyfin.start' OR EXISTS (
           SELECT 1 FROM mf_intervals gap WHERE gap.session=s.id AND gap.finish>$from AND gap.start<$until
              AND (gap.kind='unknown' OR (gap.kind='active' AND gap.position_end IS NULL))
         ) incomplete,NULL started_raw,NULL stopped_raw,NULL reported_ms,detail.bitrate,NULL paused_ms,NULL platform,s.reported_complete watched,
         (SELECT CAST(d.source_height AS TEXT) FROM mf_events e JOIN mf_playback_details d ON d.event=e.id
          WHERE e.session=detail.session AND e.stamp<$until AND d.source_height>0 ORDER BY e.id DESC LIMIT 1) quality,detail.video,detail.audio,
         ev.stamp-first.started observed_ms,ev.paused last_paused
  FROM cards c JOIN mf_sessions first ON first.id=c.root JOIN mf_sessions s ON s.id=c.latest
  JOIN mf_history_items items ON items.item=s.item
  LEFT JOIN mf_history_users u ON u.viewer=s.viewer
  LEFT JOIN mf_events ev ON ev.id=(SELECT max(id) FROM mf_events WHERE session=s.id AND stamp<$until)
  -- Keep the actual last signal for paused/ended, but show the last reliable
  -- position and metadata, including when both events are in one raw session.
  LEFT JOIN mf_events detail ON detail.id=CASE
    WHEN ev.position_ms IS NOT NULL AND ev.id NOT IN mf_history_conflicts THEN ev.id
    ELSE coalesce((SELECT e.id FROM mf_history_segments g JOIN mf_events e ON e.session=g.session
                   WHERE g.root=c.root AND e.stamp<$until AND e.position_ms IS NOT NULL
                     AND e.id NOT IN mf_history_conflicts
                   ORDER BY g.session DESC,e.id DESC LIMIT 1),
                  CASE WHEN ev.id NOT IN mf_history_conflicts THEN ev.id END) END
), history AS (
  SELECT o.*,(SELECT coalesce(sum(min(i.finish,$until)-max(i.start,$from)),0)
    FROM mf_history_segments g JOIN mf_intervals i ON i.session=g.session
    WHERE g.root=o.id AND i.finish>$from AND i.start<$until
      AND i.kind='active' AND i.position_end IS NOT NULL AND i.event NOT IN mf_history_conflicts) active_ms,estimates.extra_ms
  FROM observations o LEFT JOIN estimates ON estimates.root=o.id
  UNION ALL
  SELECT -h.archive_id,h.viewer,u.name,h.item,items.title,items.item_type,mf_stats_fold(items.title),
         h.client,h.device,h.method,h.started_utc_ms,
         -- A clock correction in an old import can put the stop before the start.
         -- Keep the card and its independent duration. ImportedStop validates the raw fallback.
         CASE WHEN typeof(h.ended_utc_ms)='integer' AND
              (h.started_utc_ms IS NULL OR h.ended_utc_ms>=h.started_utc_ms) THEN h.ended_utc_ms END,
         h.position_ms,h.runtime_ms,
         h.source='tracearr' AND (h.stopped_raw IS NULL OR coalesce(h.force_stopped,0)=1),
         h.started_raw,h.stopped_raw,h.duration_ms,h.bitrate_kbps*1000,h.paused_ms,h.platform,h.watched,
         h.quality,h.video,h.audio,NULL,NULL,NULL,NULL
  FROM mf_import_playback h JOIN mf_history_items items ON items.item=h.item
  LEFT JOIN mf_history_users u ON u.viewer=h.viewer
  WHERE $combined AND h.origin_server=$origin
    AND ((h.started_utc_ms >= $from AND h.started_utc_ms < $until)
         OR ($undated AND h.started_utc_ms IS NULL))
    AND ($personal IS NULL OR h.viewer=$personal)
    AND ($filterViewer IS NULL OR h.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(h.client)=$filterClient)
)
SELECT o.* FROM history o
WHERE ($filterMethod IS NULL
   OR ($filterMethod='unknown' AND coalesce(lower(o.method),'') NOT IN ('directplay','directstream','transcode'))
   OR lower(o.method)=$filterMethod)
  AND ($search='' OR instr(o.title_sort,$search)>0 OR instr(mf_stats_fold(o.user_name),$search)>0
    OR instr(mf_stats_fold(o.client),$search)>0 OR instr(mf_stats_fold(o.device),$search)>0
    OR instr(mf_stats_fold(o.platform),$search)>0);
CREATE UNIQUE INDEX temp.mf_history_page_id ON mf_history_page(id);
