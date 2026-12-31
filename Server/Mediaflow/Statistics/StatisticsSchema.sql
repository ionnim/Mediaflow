CREATE TABLE IF NOT EXISTS mf_sessions (
  id INTEGER PRIMARY KEY AUTOINCREMENT, transport TEXT NOT NULL, play_key TEXT,
  viewer TEXT NOT NULL, item TEXT NOT NULL, client TEXT, device_type TEXT,
  started INTEGER NOT NULL, last_seen INTEGER NOT NULL, state TEXT NOT NULL,
  source TEXT NOT NULL, source_zone TEXT NOT NULL, reported_complete INTEGER
);
CREATE UNIQUE INDEX IF NOT EXISTS mf_open_transport ON mf_sessions(transport) WHERE state IN ('playing','paused','observed');
CREATE INDEX IF NOT EXISTS mf_personal_history ON mf_sessions(viewer,id);
CREATE INDEX IF NOT EXISTS mf_session_viewer_time ON mf_sessions(viewer,started,last_seen);
CREATE INDEX IF NOT EXISTS mf_session_item ON mf_sessions(item);
CREATE TABLE IF NOT EXISTS mf_events (
  id INTEGER PRIMARY KEY, session INTEGER NOT NULL REFERENCES mf_sessions(id) ON DELETE CASCADE,
  stamp INTEGER NOT NULL, kind TEXT NOT NULL, paused INTEGER, position_ms INTEGER, runtime_ms INTEGER,
  source_id TEXT, method TEXT, bitrate INTEGER, bitrate_source TEXT, video TEXT, audio TEXT,
  audio_index INTEGER, transcode_reasons TEXT
);
CREATE INDEX IF NOT EXISTS mf_events_session ON mf_events(session,id);
CREATE INDEX IF NOT EXISTS mf_unresolved_sources ON mf_events(session,source_id,stamp)
  WHERE kind IN ('progress','poll') AND runtime_ms IS NULL AND source_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS mf_intervals (
  session INTEGER NOT NULL REFERENCES mf_sessions(id) ON DELETE CASCADE,
  start INTEGER NOT NULL, finish INTEGER NOT NULL, kind TEXT NOT NULL, event INTEGER NOT NULL REFERENCES mf_events(id) ON DELETE CASCADE,
  position_start INTEGER, position_end INTEGER
);
CREATE INDEX IF NOT EXISTS mf_intervals_time ON mf_intervals(finish,start,session);
CREATE INDEX IF NOT EXISTS mf_intervals_session ON mf_intervals(session,start);
CREATE TABLE IF NOT EXISTS mf_downloads (
  id INTEGER PRIMARY KEY, stamp INTEGER NOT NULL, viewer TEXT NOT NULL, item TEXT NOT NULL
);
-- Local-copy acknowledgements are deliberately separate from HTTP requests and proxy byte counts.
CREATE TABLE IF NOT EXISTS mf_completed_downloads (
  id INTEGER PRIMARY KEY, viewer TEXT NOT NULL, copy TEXT NOT NULL, item TEXT NOT NULL,
  stamp INTEGER NOT NULL CHECK(stamp>0), bytes INTEGER NOT NULL CHECK(bytes>0), UNIQUE(viewer,copy)
);
CREATE INDEX IF NOT EXISTS mf_completed_download_time ON mf_completed_downloads(stamp,id);
CREATE TABLE IF NOT EXISTS mf_snapshots (id INTEGER PRIMARY KEY, finished INTEGER, capped INTEGER);
CREATE TABLE IF NOT EXISTS mf_inventory (
  snapshot INTEGER NOT NULL REFERENCES mf_snapshots(id) ON DELETE CASCADE, item TEXT NOT NULL,
  PRIMARY KEY(snapshot,item)
);
CREATE TABLE IF NOT EXISTS mf_files (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, file_key TEXT NOT NULL, bytes INTEGER, video TEXT, audio TEXT,
  PRIMARY KEY(snapshot,item,file_key),
  FOREIGN KEY(snapshot,item) REFERENCES mf_inventory(snapshot,item) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mf_import_history (
  source TEXT NOT NULL, origin_server TEXT NOT NULL, origin_id TEXT NOT NULL,
  viewer TEXT NOT NULL, item TEXT NOT NULL, started_raw TEXT, started_utc_ms INTEGER,
  stopped_raw TEXT, duration_ms INTEGER, client TEXT, method TEXT,
  PRIMARY KEY(source,origin_server,origin_id)
);
CREATE INDEX IF NOT EXISTS mf_import_viewer ON mf_import_history(viewer,started_utc_ms);
-- The implicit rowid suffix supports reverse cursor scans without sorting the whole year.
CREATE INDEX IF NOT EXISTS mf_import_viewer_cursor ON mf_import_history(viewer,origin_server);
CREATE INDEX IF NOT EXISTS mf_import_date ON mf_import_history(started_utc_ms);
CREATE INDEX IF NOT EXISTS mf_sessions_last_seen ON mf_sessions(last_seen);
CREATE INDEX IF NOT EXISTS mf_sessions_transport ON mf_sessions(transport,last_seen);
CREATE INDEX IF NOT EXISTS mf_transport_sequence ON mf_sessions(transport,id);
CREATE INDEX IF NOT EXISTS mf_transport_item_sequence ON mf_sessions(transport,item,id);
CREATE INDEX IF NOT EXISTS mf_unknown_intervals ON mf_intervals(session,start) WHERE kind='unknown';
CREATE INDEX IF NOT EXISTS mf_download_stamp ON mf_downloads(stamp);
CREATE TABLE IF NOT EXISTS mf_collection_windows (
  started INTEGER PRIMARY KEY,
  observed_until INTEGER NOT NULL CHECK(observed_until >= started)
);
-- Historical watermark from installations that already deleted observations. New installations leave it empty.
CREATE TABLE IF NOT EXISTS mf_retention (
  id INTEGER PRIMARY KEY CHECK(id=1),
  deleted_before INTEGER NOT NULL
);
