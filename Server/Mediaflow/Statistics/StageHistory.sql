-- Group only consecutive observations on one transport. Keep raw session IDs
-- independent for live controls, including when a client restarts its player.
DROP TABLE IF EXISTS temp.mf_history_segments;
CREATE TEMP TABLE mf_history_segments AS
WITH links AS (
  SELECT s.id,s.transport,a.id before_id,b.id after_id,
    CASE WHEN a.source_id IS b.source_id COLLATE NOCASE
      AND (a.runtime_ms IS NULL OR b.runtime_ms IS NULL OR a.runtime_ms=b.runtime_ms)
      AND (
        -- A timeout can span a slow heartbeat. Beyond the short polling window
        -- require both the same playback and a plausible advance on the same file.
        (p.state='signalLost' AND s.source IN ('jellyfin.progress','jellyfin.poll')
          AND (s.play_key IS NULL OR s.play_key=coalesce(p.play_key,
            (SELECT x.play_key FROM mf_sessions x WHERE x.transport=s.transport AND x.id<p.id
              AND x.play_key IS NOT NULL ORDER BY x.id DESC LIMIT 1),s.play_key))
          AND (b.kind='poll' OR a.kind='poll' OR a.position_ms IS NULL OR b.position_ms IS NULL
            OR b.position_ms>1000 OR a.position_ms<=1000)
          AND (s.play_key=p.play_key OR (a.source_id IS NOT NULL AND
            (b.kind='poll' OR a.kind='poll' OR b.position_ms>=a.position_ms)))
          AND (s.started-p.last_seen<=120000 OR
            (a.source_id IS NOT NULL AND b.position_ms>a.position_ms
             AND abs(b.position_ms-a.position_ms-(s.started-p.last_seen))<=5000)))
        -- Repeated starts without a key, or progress with a rotating key, can
        -- replace a running observation. Never merge a restart from the beginning.
        OR (p.state='replaced' AND a.source_id IS NOT NULL AND a.paused=0
          AND (b.kind='progress' OR (b.kind='start' AND (s.play_key IS NULL OR p.play_key IS NULL)))
          AND a.position_ms>=0 AND b.position_ms>a.position_ms AND b.position_ms>1000
          AND abs(b.position_ms-a.position_ms-(s.started-p.last_seen))<=2000)
        -- Reconnecting the very same playback at its stop position is different
        -- from resuming later in a fresh playback or replaying a completed item.
        OR (p.state='stopped' AND b.kind='start' AND a.kind='stop' AND s.play_key=p.play_key
          AND a.source_id IS NOT NULL AND s.started-p.last_seen<=15000
          AND a.position_ms>1000 AND b.position_ms>1000 AND abs(b.position_ms-a.position_ms)<=1000)
      ) THEN NULL ELSE s.id END boundary
  FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
  LEFT JOIN mf_sessions p ON p.id=(
    SELECT max(x.id) FROM mf_sessions x WHERE x.transport=s.transport AND x.id<s.id)
    AND p.state IN ('signalLost','replaced','stopped') AND coalesce(p.reported_complete,0)=0
    AND p.last_seen >= $from AND s.started-p.last_seen BETWEEN 0 AND 315000
    AND p.item=s.item AND p.viewer=s.viewer AND p.client IS s.client AND p.device_type IS s.device_type
    AND (p.state!='stopped' OR s.play_key=p.play_key)
  LEFT JOIN mf_events a ON a.id=(SELECT max(id) FROM mf_events WHERE session=p.id)
  LEFT JOIN mf_events b ON b.id=CASE WHEN a.id IS NOT NULL THEN (SELECT min(id) FROM mf_events WHERE session=s.id) END
  WHERE s.last_seen >= $from AND s.started < $until
    AND ($personal IS NULL OR s.viewer=$personal)
    AND ($filterViewer IS NULL OR s.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(s.client)=$filterClient)
)
-- INTEGER affinity lets SQLite use mf_history_root for each card.
SELECT id session,CAST(max(boundary) OVER (PARTITION BY transport ORDER BY id) AS INTEGER) root,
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
    AND a.source_id IS NOT NULL AND a.source_id=b.source_id COLLATE NOCASE
    AND (a.runtime_ms IS NULL OR b.runtime_ms IS NULL OR a.runtime_ms=b.runtime_ms)
    AND b.stamp>$from AND a.stamp<$until AND b.stamp-a.stamp BETWEEN 1000 AND 315000
    AND a.position_ms>=0 AND b.position_ms>a.position_ms
    AND (coalesce(b.runtime_ms,a.runtime_ms,0)<=0 OR b.position_ms<=coalesce(b.runtime_ms,a.runtime_ms))
    AND abs(b.position_ms-a.position_ms-(b.stamp-a.stamp))<=max(250,min(5000,(b.stamp-a.stamp)*0.1))
  GROUP BY u.root
), observations AS (
  SELECT first.id,s.viewer,u.name user_name,s.item,items.title,items.item_type,mf_stats_fold(items.title) title_sort,
         s.client,s.device_type device,ev.method,first.started,
         CASE WHEN s.state NOT IN ('playing','paused','observed') AND s.last_seen<$until THEN s.last_seen END ended,
         ev.position_ms,ev.runtime_ms,
         first.id!=s.id OR s.state!='stopped' OR s.source!='jellyfin.start' OR EXISTS (
           SELECT 1 FROM mf_intervals gap WHERE gap.session=s.id AND gap.finish>$from AND gap.start<$until
              AND (gap.kind='unknown' OR (gap.kind='active' AND gap.position_end IS NULL))
         ) incomplete,NULL started_raw,NULL stopped_raw,NULL reported_ms,ev.bitrate,NULL paused_ms,NULL platform,s.reported_complete watched,
         (SELECT CAST(d.source_height AS TEXT) FROM mf_events e JOIN mf_playback_details d ON d.event=e.id
          WHERE e.session=s.id AND e.stamp<$until AND d.source_height>0 ORDER BY e.id DESC LIMIT 1) quality,ev.video,ev.audio
  FROM cards c JOIN mf_sessions first ON first.id=c.root JOIN mf_sessions s ON s.id=c.latest
  JOIN mf_history_items items ON items.item=s.item
  LEFT JOIN mf_history_users u ON u.viewer=s.viewer
  LEFT JOIN mf_events ev ON ev.id=(SELECT max(id) FROM mf_events WHERE session=s.id AND stamp<$until)
), history AS (
  SELECT o.*,(SELECT coalesce(sum(min(i.finish,$until)-max(i.start,$from)),0)
    FROM mf_history_segments g JOIN mf_intervals i ON i.session=g.session
    WHERE g.root=o.id AND i.finish>$from AND i.start<$until
      AND i.kind='active' AND i.position_end IS NOT NULL) active_ms,estimates.extra_ms
  FROM observations o LEFT JOIN estimates ON estimates.root=o.id
  UNION ALL
  SELECT -h.archive_id,h.viewer,u.name,h.item,items.title,items.item_type,mf_stats_fold(items.title),
         h.client,h.device,h.method,h.started_utc_ms,h.ended_utc_ms,h.position_ms,h.runtime_ms,
         h.source='tracearr' AND (h.stopped_raw IS NULL OR coalesce(h.force_stopped,0)=1),
         h.started_raw,h.stopped_raw,h.duration_ms,h.bitrate_kbps*1000,h.paused_ms,h.platform,h.watched,
         h.quality,h.video,h.audio,NULL,NULL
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
