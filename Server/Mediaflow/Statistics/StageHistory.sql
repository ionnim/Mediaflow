-- Older collectors timed out between reports even while Jellyfin still had the player.
-- Link only consecutive fragments on the same transport, before sorting or paging.
DROP TABLE IF EXISTS temp.mf_history_segments;
CREATE TEMP TABLE mf_history_segments AS
WITH boundaries AS (
  SELECT s.id,s.transport,CASE WHEN p.state='signalLost' AND p.last_seen >= $from
    AND p.item=s.item AND p.viewer=s.viewer AND p.client IS s.client
    AND s.started-p.last_seen BETWEEN 0 AND 120000
    -- An intervening keyless poll must not join different known playback IDs.
    AND (s.play_key IS NULL OR s.play_key=coalesce(p.play_key,
        (SELECT x.play_key FROM mf_sessions x WHERE x.transport=s.transport AND x.id<p.id
          AND x.play_key IS NOT NULL ORDER BY x.id DESC LIMIT 1),s.play_key))
    AND EXISTS (
      SELECT 1 FROM mf_events a,mf_events b
      WHERE a.id=(SELECT max(id) FROM mf_events WHERE session=p.id)
        AND b.id=(SELECT min(id) FROM mf_events WHERE session=s.id)
        AND a.source_id IS b.source_id
        AND (s.play_key=p.play_key OR (a.source_id IS NOT NULL AND
          (b.kind='poll' OR a.kind='poll' OR b.position_ms>=a.position_ms)))
    ) THEN NULL ELSE s.id END boundary
  FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
  LEFT JOIN mf_sessions p ON p.id=CASE WHEN s.source IN ('jellyfin.progress','jellyfin.poll')
    THEN (SELECT max(x.id) FROM mf_sessions x WHERE x.transport=s.transport AND x.id<s.id) END
  WHERE s.last_seen >= $from AND s.started < $until
    AND ($personal IS NULL OR s.viewer=$personal)
    AND ($filterViewer IS NULL OR s.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(s.client)=$filterClient)
)
-- Preserve INTEGER affinity on the window result so a lookup by a session's integer
-- primary key can use mf_history_root instead of scanning all fragments for every row.
SELECT id session,CAST(max(boundary) OVER (PARTITION BY transport ORDER BY id) AS INTEGER) root FROM boundaries;
CREATE INDEX temp.mf_history_root ON mf_history_segments(root,session);
CREATE TEMP TABLE mf_history_page AS
WITH cards AS (
  SELECT root,max(session) latest FROM mf_history_segments GROUP BY root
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
      AND i.kind='active' AND i.position_end IS NOT NULL) active_ms
  FROM observations o
  UNION ALL
  SELECT -h.archive_id,h.viewer,u.name,h.item,items.title,items.item_type,mf_stats_fold(items.title),
         h.client,h.device,h.method,h.started_utc_ms,h.ended_utc_ms,h.position_ms,h.runtime_ms,
         h.source='tracearr' AND (h.stopped_raw IS NULL OR coalesce(h.force_stopped,0)=1),
         h.started_raw,h.stopped_raw,h.duration_ms,h.bitrate_kbps*1000,h.paused_ms,h.platform,h.watched,
         h.quality,h.video,h.audio,NULL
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
