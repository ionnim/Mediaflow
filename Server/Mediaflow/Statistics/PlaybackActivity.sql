-- Active intervals have a maximum duration of 30 seconds; each crosses at most one hour boundary.
WITH pieces AS (
  SELECT a,min(b,(a/3600000+1)*3600000) b FROM mf_pa_active
  UNION ALL SELECT (a/3600000+1)*3600000,b FROM mf_pa_active WHERE b>(a/3600000+1)*3600000
), edges AS (
  SELECT a/3600000 hour,a stamp,1 delta FROM pieces
  UNION ALL SELECT a/3600000,b,-1 FROM pieces
), levels AS (
  SELECT hour,stamp,sum(sum(delta)) OVER(PARTITION BY hour ORDER BY stamp) concurrent
  FROM edges GROUP BY hour,stamp
), peaks AS (
  SELECT hour,max(concurrent) peak FROM levels GROUP BY hour
), active AS (
  SELECT a/3600000 hour,sum(b-a) ms FROM pieces GROUP BY hour
), starts AS (
  SELECT started/3600000 hour,count(*) n FROM mf_pa_sessions
  WHERE id=root AND started >= $from AND source='jellyfin.start' GROUP BY hour
), hours AS (SELECT hour FROM active UNION SELECT hour FROM starts)
, buckets AS (
SELECT hour*3600000 hourUtcMs,cast(strftime('%w',hour*3600,'unixepoch') AS INTEGER) weekdayUtc,
       cast(strftime('%H',hour*3600,'unixepoch') AS INTEGER) hourOfDayUtc,
       coalesce(starts.n,0) sessionStarts,coalesce(active.ms,0) activeStreamMs,coalesce(peaks.peak,0) peakConcurrentStreams
FROM hours LEFT JOIN starts USING(hour) LEFT JOIN active USING(hour) LEFT JOIN peaks USING(hour)
 )
