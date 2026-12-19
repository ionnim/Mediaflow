WITH ordered AS (
  SELECT v.*, lag(series_id) OVER w previous_series,lag(season) OVER w previous_season,
         lag(episode_end) OVER w previous_episode,lag(last_seen) OVER w previous_end,
         lag(outcome) OVER w previous_outcome,lag(stops=sessions) OVER w previous_stopped,
         max(last_seen) OVER(PARTITION BY viewer ORDER BY first_seen,view_id
                           ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prior_end
  FROM mf_pa_views v WINDOW w AS (PARTITION BY viewer ORDER BY first_seen,view_id)
), boundaries AS (
  SELECT *,CASE WHEN series_id=previous_series AND season=previous_season AND season>=1 AND episode=previous_episode+1
                 AND previous_outcome='completed' AND previous_stopped=1 AND outcome='completed'
                 AND first_seen>=prior_end AND first_seen BETWEEN previous_end AND previous_end+1800000
                 THEN 0 ELSE 1 END boundary
  FROM ordered
), runs AS (
  SELECT *,sum(boundary) OVER(PARTITION BY viewer ORDER BY first_seen,view_id) run FROM boundaries
)
SELECT viewer userId,series_id seriesId,season,min(episode) firstEpisode,max(episode_end) lastEpisode,
       count(DISTINCT item) episodes,min(first_seen) startedUtcMs,max(last_seen) endedUtcMs,sum(active_ms) activeStreamMs
FROM runs JOIN mf_pa_series permitted ON permitted.id=runs.series_id
WHERE outcome='completed' AND stops=sessions AND starts>0 AND first_seen >= $from AND last_seen<$until
GROUP BY viewer,series_id,season,run HAVING count(DISTINCT item)>=3
ORDER BY endedUtcMs DESC,userId,seriesId,season,run LIMIT $limit OFFSET $offset;
