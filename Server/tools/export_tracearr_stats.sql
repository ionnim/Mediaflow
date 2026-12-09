-- Run with psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 -v source_server_id=... -f ...
-- on a restored, isolated Tracearr PostgreSQL copy. stdout contains only this projection.
SET TIME ZONE 'UTC';
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT EXISTS (
  SELECT 1 FROM pg_attribute WHERE attrelid='sessions'::regclass AND attname='bitrate' AND NOT attisdropped
) AS has_bitrate \gset
SELECT to_regclass('media_downloads') IS NOT NULL AS has_downloads,
       to_regclass('library_snapshots') IS NOT NULL AS has_snapshots \gset
\if :has_bitrate
  \set source_bitrate 's.bitrate'
\else
  \set source_bitrate 'NULL::integer'
\endif
COPY (
  SELECT b.machine_identifier AS source_server_id, s.id AS record_id,
         u.external_id AS user_id, s.rating_key AS item_id, s.started_at, s.stopped_at,
         s.duration_ms, s.product AS client, s.video_decision AS method, :source_bitrate AS bitrate_kbps,
         'session' AS record_type,
         (SELECT coalesce(jsonb_object_agg(key,value), '{}'::jsonb) FROM jsonb_each(to_jsonb(s))
          WHERE key IN ('session_key','external_session_id','state','media_type','media_title','grandparent_title','year','season_number','episode_number',
                        'rating_key','parent_rating_key','grandparent_rating_key','server_version_key','media_id',
                        'show_media_id','imdb_id','tmdb_id','tvdb_id','last_seen_at','duration_ms','total_duration_ms','progress_ms',
                        'last_paused_at','paused_duration_ms','reference_id','watched','force_stopped','short_session',
                        'player_name','device','platform','quality','is_transcode','audio_decision','channel_title','artist_name',
                        'is_local','geo_city','geo_region','geo_country',
                        'album_name','track_number','disc_number','source_video_codec','source_video_width',
                        'source_video_height','source_audio_codec','source_audio_channels','stream_video_codec',
                        'stream_audio_codec','source_video_details','source_audio_details','stream_video_details',
                        'stream_audio_details','transcode_info','subtitle_info') AND value <> 'null'::jsonb) AS facts
  FROM sessions s JOIN servers b ON b.id=s.server_id
  LEFT JOIN server_users u ON u.id=s.server_user_id AND u.server_id=s.server_id
  WHERE b.type='jellyfin' AND replace(lower(b.machine_identifier),'-','')=
        replace(lower(:'source_server_id'),'-','')
  ORDER BY s.started_at,s.id
) TO STDOUT WITH (FORMAT CSV, HEADER TRUE);
\if :has_downloads
COPY (
  SELECT b.machine_identifier, d.id, u.external_id, d.rating_key, d.first_seen_at, d.last_seen_at,
         NULL, NULL, NULL, NULL, 'download',
         (SELECT coalesce(jsonb_object_agg(key,value), '{}'::jsonb) FROM jsonb_each(to_jsonb(d))
          WHERE key IN ('rating_key','title','app','device','source','request_count','video_resolution','video_codec',
                        'video_dynamic_range','container','file_size_bytes','delivered_bytes','media_id','product',
                        'platform','delivered_video_codec','delivered_audio_codec','delivered_container',
                        'delivered_bitrate_kbps','delivered_resolution','completion_percent') AND value <> 'null'::jsonb)
  FROM media_downloads d JOIN servers b ON b.id=d.server_id
  LEFT JOIN server_users u ON u.id=d.server_user_id AND u.server_id=d.server_id
  WHERE b.type='jellyfin' AND replace(lower(b.machine_identifier),'-','')=replace(lower(:'source_server_id'),'-','')
  ORDER BY d.first_seen_at,d.id
) TO STDOUT WITH (FORMAT CSV);
\endif
\if :has_snapshots
COPY (
  SELECT b.machine_identifier, l.id, NULL, l.library_id, l.snapshot_time, NULL,
         NULL, NULL, NULL, NULL, 'library',
         (SELECT coalesce(jsonb_object_agg(key,value), '{}'::jsonb) FROM jsonb_each(to_jsonb(l))
          WHERE key IN ('item_count','total_size','movie_count','episode_count','season_count','show_count','music_count',
                        'count_8k','count_4k','count_1440p','count_1080p','count_720p','count_480p','count_sd','hevc_count',
                        'h264_count','av1_count','count_high_quality','version_count') AND value <> 'null'::jsonb)
  FROM library_snapshots l JOIN servers b ON b.id=l.server_id
  WHERE b.type='jellyfin' AND replace(lower(b.machine_identifier),'-','')=replace(lower(:'source_server_id'),'-','')
  ORDER BY l.snapshot_time,l.id
) TO STDOUT WITH (FORMAT CSV);
\endif
COMMIT;
