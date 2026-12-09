SELECT count(*) observedViews,coalesce(sum(sessions),0) sessions,
       count(*) FILTER(WHERE active_ms>0) confirmedViews,
       count(*) FILTER(WHERE outcome='completed') completedViews,
       count(DISTINCT v.item) FILTER(WHERE active_ms>0 AND m.kind='movie') movies,
       count(DISTINCT v.item) FILTER(WHERE active_ms>0 AND m.kind='episode') episodes
FROM mf_pa_views v JOIN mf_year_media m USING(item)
