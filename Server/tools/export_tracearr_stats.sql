-- Run with psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 -v source_server_id=... -f ...
-- on a restored, isolated Tracearr PostgreSQL copy. stdout contains only this projection.
SET TIME ZONE 'UTC';
SELECT EXISTS (
  SELECT 1 FROM pg_attribute WHERE attrelid='sessions'::regclass AND attname='bitrate' AND NOT attisdropped
) AS has_bitrate \gset
\if :has_bitrate
  \set source_bitrate 's.bitrate'
\else
  \set source_bitrate 'NULL::integer'
\endif
COPY (
  SELECT b.machine_identifier AS source_server_id, s.id AS record_id,
         u.external_id AS user_id, s.rating_key AS item_id, s.started_at, s.stopped_at,
         s.duration_ms, s.product AS client, s.video_decision AS method, :source_bitrate AS bitrate_kbps
  FROM sessions s JOIN servers b ON b.id=s.server_id
  JOIN server_users u ON u.id=s.server_user_id AND u.server_id=s.server_id
  WHERE b.type='jellyfin' AND replace(lower(b.machine_identifier),'-','')=
        replace(lower(:'source_server_id'),'-','') AND s.stopped_at IS NOT NULL
  ORDER BY s.started_at,s.id
) TO STDOUT WITH (FORMAT CSV, HEADER TRUE);
