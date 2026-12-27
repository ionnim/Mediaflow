-- Sum clipped, nonoverlapping intervals per viewer, then sum across viewers.
WITH ranges AS (
    SELECT p.viewer, max(i.start,$from) a, min(i.finish,$until) b
    FROM mf_history_page p JOIN mf_history_segments g ON g.root=p.id JOIN mf_intervals i ON i.session=g.session
    WHERE i.finish>$from AND i.start<$until AND i.kind='active' AND i.position_end IS NOT NULL
      AND i.event NOT IN mf_history_conflicts
), previous AS (
    SELECT a,b,max(b) OVER (PARTITION BY viewer ORDER BY a,b
        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev FROM ranges
)
SELECT (SELECT count(*) FROM mf_history_page),coalesce(sum(max(0,b-max(a,coalesce(prev,a)))),0),
       (SELECT sum(reported_ms) FROM mf_history_page),(SELECT count(*) FROM mf_history_page WHERE id>0)
FROM previous
