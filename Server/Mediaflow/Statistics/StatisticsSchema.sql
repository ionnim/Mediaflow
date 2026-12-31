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

-- Jellyfin's progress event has no playback rate. Derive a rate only from
-- successive client positions on the same edition. Join the next event by
-- sequence, so a missing position, pause or poll cannot be skipped.
CREATE VIEW IF NOT EXISTS mf_rate_sample AS
SELECT i.session,i.start,i.finish,i.event,i.kind,n.id next_event,
       e.position_ms p,n.position_ms q,(n.position_ms-e.position_ms)*1.0/(i.finish-i.start) speed
FROM mf_intervals i
JOIN mf_events e ON e.id=i.event AND e.session=i.session AND e.stamp=i.start
JOIN mf_events n ON n.id=(SELECT id FROM mf_events
                         WHERE session=i.session AND id>i.event ORDER BY id LIMIT 1)
WHERE i.kind IN ('unknown','active') AND i.finish-i.start BETWEEN 1000 AND 30000
  AND e.kind IN ('start','progress') AND n.kind IN ('progress','stop') AND n.stamp=i.finish
  AND e.paused=0 AND nullif(trim(e.source_id),'') IS NOT NULL AND e.source_id=n.source_id
  AND e.position_ms>=0 AND n.position_ms>e.position_ms
  AND abs((n.position_ms-e.position_ms)-(i.finish-i.start))>max(250,min(1000,(i.finish-i.start)*0.1))
  AND (e.runtime_ms IS NULL OR n.runtime_ms IS NULL OR e.runtime_ms=n.runtime_ms)
  AND (e.runtime_ms IS NULL OR e.runtime_ms<=0 OR n.position_ms<=e.runtime_ms)
  AND (n.runtime_ms IS NULL OR n.runtime_ms<=0 OR n.position_ms<=n.runtime_ms);

-- Three adjacent intervals, including the first two when the third confirms
-- the rate. Anchor the search in the partial index of unknown intervals.
CREATE VIEW IF NOT EXISTS mf_rate_run AS
SELECT c.session,c.finish,c.start last_start,x.rowid slice,
       CASE x.event WHEN a.event THEN a.p WHEN b.event THEN b.p ELSE c.p END p,
       CASE x.event WHEN a.event THEN b.p WHEN b.event THEN c.p ELSE c.q END q
FROM mf_rate_sample c
CROSS JOIN mf_rate_sample b ON b.session=c.session AND b.start BETWEEN c.start-30000 AND c.start-1000
  AND b.next_event=c.event AND b.finish=c.start
CROSS JOIN mf_rate_sample a ON a.session=b.session AND a.start BETWEEN b.start-30000 AND b.start-1000
  AND a.next_event=b.event AND a.finish=b.start
CROSS JOIN mf_intervals x ON x.session=c.session AND x.start BETWEEN a.start AND c.start
  AND x.kind='unknown' AND x.event IN (a.event,b.event,c.event)
WHERE c.kind='unknown' AND min(a.speed,b.speed,c.speed)>=0.25
  AND max(a.speed,b.speed,c.speed)<=4.0
  AND max(a.speed,b.speed,c.speed)<=1.08*min(a.speed,b.speed,c.speed);

CREATE TRIGGER IF NOT EXISTS mf_confirm_rate AFTER INSERT ON mf_events
WHEN NEW.kind IN ('progress','stop') AND NEW.position_ms IS NOT NULL
  AND EXISTS (SELECT 1 FROM mf_intervals WHERE session=NEW.session AND kind='unknown'
              AND start BETWEEN NEW.stamp-30000 AND NEW.stamp-1000 AND finish=NEW.stamp)
BEGIN
  UPDATE mf_intervals SET kind='active',position_start=r.p,position_end=r.q
  FROM (SELECT DISTINCT slice,p,q FROM mf_rate_run
        WHERE session=NEW.session AND finish=NEW.stamp
          AND last_start BETWEEN NEW.stamp-30000 AND NEW.stamp-1000) r
  WHERE mf_intervals.rowid=r.slice;
END;

-- One-time repair of derived intervals only. Existing raw events, pauses
-- and confirmed intervals are kept intact, including after a retry.
CREATE TABLE IF NOT EXISTS mf_interval_migrations(version INTEGER PRIMARY KEY);
UPDATE mf_intervals SET kind='active',position_start=r.p,position_end=r.q
FROM (SELECT DISTINCT slice,p,q FROM (SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM mf_interval_migrations WHERE version=2))
      CROSS JOIN mf_rate_run) r
WHERE mf_intervals.rowid=r.slice;
INSERT OR IGNORE INTO mf_interval_migrations VALUES(2);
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
