-- Evaluated before inserting the new observation. The preceding report describes the interval.
-- Confirm ordinary speed here. After the new event arrives, mf_confirm_rate
-- can promote a run at another speed, including its initial unknown intervals.
INSERT INTO mf_intervals(session,start,finish,kind,event,position_start,position_end)
SELECT session,stamp,$at,
       CASE WHEN $at-stamp>30000 OR kind='poll' THEN 'unknown'
            WHEN paused=1 THEN 'paused'
            WHEN contiguous THEN 'active'
            ELSE 'unknown' END, id,
       CASE WHEN contiguous THEN position_ms END, CASE WHEN contiguous THEN $position END
FROM (
  SELECT *, paused=0 AND kind!='poll' AND $at-stamp<=30000 AND position_ms>=0
         AND $position>position_ms AND $source IS source_id
         AND abs(($position-position_ms)-($at-stamp)) <= max(250,min(1000,($at-stamp)*0.1))
         AND (runtime_ms IS NULL OR runtime_ms<=0 OR $position<=runtime_ms) AS contiguous
  FROM mf_events WHERE session=$id ORDER BY id DESC LIMIT 1
)
WHERE stamp<$at;
