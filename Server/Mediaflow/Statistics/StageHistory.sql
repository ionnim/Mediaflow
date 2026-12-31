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
              AND (gap.kind='unknown' OR (gap.kind='active' AND (gap.position_start IS NULL OR gap.position_end IS NULL OR gap.event IN mf_invalid_intervals)))
         ) incomplete,NULL started_raw,NULL stopped_raw,NULL reported_ms,detail.bitrate,NULL paused_ms,NULL platform,s.reported_complete watched,
         (SELECT CAST(d.source_height AS TEXT) FROM mf_events e JOIN mf_playback_details d ON d.event=e.id
          WHERE e.session=detail.session AND e.stamp<$until AND d.source_height>0 AND e.id NOT IN mf_history_conflicts ORDER BY e.id DESC LIMIT 1) quality,detail.video,detail.audio,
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
  WHERE ($filterViewer IS NULL OR s.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(s.client)=$filterClient)
), history AS (
  SELECT o.*,(SELECT coalesce(sum(min(i.finish,$until)-max(i.start,$from)),0)
    FROM mf_history_segments g JOIN mf_confirmed_intervals i ON i.session=g.session
    WHERE g.root=o.id AND i.finish>$from AND i.start<$until) active_ms,estimates.extra_ms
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
         h.started_raw,h.stopped_raw,CASE WHEN h.duration_ms>=0 THEN h.duration_ms END,h.bitrate_kbps*1000,h.paused_ms,h.platform,h.watched,
         h.quality,h.video,h.audio,NULL,NULL,NULL,NULL
  FROM mf_import_playback h JOIN mf_visible v ON v.item=h.item JOIN mf_history_items items ON items.item=h.item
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
