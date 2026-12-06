CREATE TEMP TABLE mf_history_page AS
WITH observations AS (
  SELECT s.id,s.viewer,u.name user_name,s.item,items.title,items.item_type,mf_stats_fold(items.title) title_sort,
         s.client,s.device_type device,ev.method,s.started,
         CASE WHEN s.state NOT IN ('playing','paused','observed') AND s.last_seen<$until THEN s.last_seen END ended,
         ev.position_ms,ev.runtime_ms,
         s.state!='stopped' OR s.source!='jellyfin.start' OR EXISTS (
           SELECT 1 FROM mf_intervals gap WHERE gap.session=s.id AND gap.finish>$from AND gap.start<$until
              AND (gap.kind='unknown' OR (gap.kind='active' AND gap.position_end IS NULL))
         ) incomplete
  FROM mf_sessions s
  JOIN mf_history_items items ON items.item=s.item
  LEFT JOIN mf_history_users u ON u.viewer=s.viewer
  LEFT JOIN mf_events ev ON ev.id=(SELECT max(id) FROM mf_events WHERE session=s.id AND stamp<$until)
  WHERE s.last_seen >= $from AND s.started < $until
    AND ($personal IS NULL OR s.viewer=$personal)
    AND ($filterViewer IS NULL OR s.viewer=$filterViewer)
    AND ($filterClient IS NULL OR mf_stats_fold(s.client)=$filterClient)
)
SELECT o.*,
  (SELECT coalesce(sum(min(i.finish,$until)-max(i.start,$from)),0)
    FROM mf_intervals i WHERE i.session=o.id AND i.finish>$from AND i.start<$until
      AND i.kind='active' AND i.position_end IS NOT NULL) active_ms
FROM observations o
WHERE ($filterMethod IS NULL
   OR ($filterMethod='unknown' AND coalesce(lower(o.method),'') NOT IN ('directplay','directstream','transcode'))
   OR lower(o.method)=$filterMethod)
  AND ($search='' OR instr(o.title_sort,$search)>0 OR instr(mf_stats_fold(o.user_name),$search)>0
    OR instr(mf_stats_fold(o.client),$search)>0 OR instr(mf_stats_fold(o.device),$search)>0);
CREATE UNIQUE INDEX temp.mf_history_page_id ON mf_history_page(id);
