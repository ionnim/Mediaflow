CREATE TABLE IF NOT EXISTS mf_import_tracearr_session (
  source TEXT NOT NULL DEFAULT 'tracearr' CHECK(source='tracearr'),
  origin_server TEXT NOT NULL, origin_id TEXT NOT NULL,
  facts TEXT NOT NULL CHECK(json_valid(facts)),
  PRIMARY KEY(source,origin_server,origin_id),
  FOREIGN KEY(source,origin_server,origin_id) REFERENCES mf_import_history(source,origin_server,origin_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mf_import_tracearr_download (
  origin_server TEXT NOT NULL, origin_id TEXT NOT NULL, viewer TEXT, item TEXT NOT NULL,
  first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL,
  facts TEXT NOT NULL CHECK(json_valid(facts)),
  PRIMARY KEY(origin_server,origin_id)
);
CREATE INDEX IF NOT EXISTS mf_import_download_date ON mf_import_tracearr_download(origin_server,first_seen,item);
CREATE TABLE IF NOT EXISTS mf_import_tracearr_library (
  origin_server TEXT NOT NULL, origin_id TEXT NOT NULL, library TEXT NOT NULL,
  stamp INTEGER NOT NULL, facts TEXT NOT NULL CHECK(json_valid(facts)),
  PRIMARY KEY(origin_server,origin_id),
  UNIQUE(origin_server,library,stamp)
);
CREATE INDEX IF NOT EXISTS mf_import_library_date ON mf_import_tracearr_library(origin_server,library,stamp);

-- Match inside one server's history on read, without changing either source.
CREATE INDEX IF NOT EXISTS mf_session_viewer_item_start ON mf_sessions(viewer,item,started);
DROP VIEW IF EXISTS mf_import_playback;
CREATE VIEW IF NOT EXISTS mf_import_playback AS
SELECT h.rowid archive_id,h.source,h.origin_server,h.origin_id,h.viewer,h.item,h.started_raw,h.started_utc_ms,
       h.stopped_raw,h.duration_ms,h.client,h.method video_decision,b.bitrate_kbps,
       json_extract(d.facts,'$.ended_utc_ms') ended_utc_ms,
       coalesce(CAST(round((julianday(json_extract(d.facts,'$.last_seen_at'))-2440587.5)*86400000) AS INTEGER),
                json_extract(d.facts,'$.ended_utc_ms'),
                h.started_utc_ms) last_seen_utc_ms,
       json_extract(d.facts,'$.total_duration_ms') runtime_ms,json_extract(d.facts,'$.progress_ms') position_ms,
       json_extract(d.facts,'$.paused_duration_ms') paused_ms,json_extract(d.facts,'$.watched') watched,
       json_extract(d.facts,'$.force_stopped') force_stopped,
       coalesce(json_extract(d.facts,'$.player_name'),json_extract(d.facts,'$.device'),json_extract(d.facts,'$.platform')) device,
       json_extract(d.facts,'$.platform') platform,
       coalesce(json_extract(d.facts,'$.quality'),CAST(json_extract(d.facts,'$.source_video_height') AS TEXT)) quality,
       json_extract(d.facts,'$.source_video_codec') video,json_extract(d.facts,'$.source_audio_codec') audio,
       CASE
         WHEN lower(h.method) LIKE 'transcode%' OR lower(json_extract(d.facts,'$.audio_decision'))='transcode'
              OR json_extract(d.facts,'$.is_transcode')=1 THEN 'Transcode'
         WHEN lower(h.method) IN ('copy','directstream') OR lower(json_extract(d.facts,'$.audio_decision'))='copy' THEN 'DirectStream'
         WHEN lower(h.method)='directplay' AND (h.source='playbackReporting' OR
              lower(json_extract(d.facts,'$.audio_decision'))='directplay' OR json_extract(d.facts,'$.is_transcode')=0)
              THEN 'DirectPlay'
       END method
FROM mf_import_history h
LEFT JOIN mf_import_tracearr_session d USING(source,origin_server,origin_id)
LEFT JOIN mf_import_tracearr_bitrate b USING(source,origin_server,origin_id)
WHERE h.source!='tracearr' OR h.started_utc_ms IS NULL OR NOT EXISTS (
  SELECT 1 FROM mf_sessions s
  WHERE s.viewer=h.viewer AND s.item=h.item
    AND s.started BETWEEN h.started_utc_ms-5000 AND h.started_utc_ms+5000
    AND (coalesce(h.duration_ms,0)=0 OR s.last_seen>s.started)
    AND (h.client IS NULL OR s.client IS NULL OR trim(h.client)=trim(s.client) COLLATE NOCASE)
    AND CASE WHEN nullif(trim(json_extract(d.facts,'$.session_key')),'') IS NOT NULL THEN
      -- A Jellyfin transport can be reused after the player closes. Apart
      -- from an exact start, require actual overlap even with a matching key.
      s.transport=trim(json_extract(d.facts,'$.session_key')) AND
      (s.started=h.started_utc_ms OR
       min(s.last_seen,coalesce(json_extract(d.facts,'$.ended_utc_ms'),h.started_utc_ms+h.duration_ms))
         > max(s.started,h.started_utc_ms))
    ELSE
      -- Older exports lack the key. A close start alone proves nothing.
      -- Require a matching end (or duration for an old projection), overlap,
      -- and just one possible session for this profile, item and client.
      abs(s.started-h.started_utc_ms)<=1000
      AND min(s.last_seen,coalesce(json_extract(d.facts,'$.ended_utc_ms'),h.started_utc_ms+h.duration_ms))
            > max(s.started,h.started_utc_ms)
      AND abs(s.last_seen-coalesce(json_extract(d.facts,'$.ended_utc_ms'),h.started_utc_ms+h.duration_ms))<=1000
      AND NOT EXISTS (
        SELECT 1 FROM mf_sessions other WHERE other.viewer=h.viewer AND other.item=h.item
          AND other.id!=s.id AND other.started BETWEEN h.started_utc_ms-1000 AND h.started_utc_ms+1000
          AND (h.client IS NULL OR other.client IS NULL OR trim(h.client)=trim(other.client) COLLATE NOCASE)
      )
    END
);
