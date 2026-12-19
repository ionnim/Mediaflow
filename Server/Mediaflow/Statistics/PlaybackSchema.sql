CREATE TABLE IF NOT EXISTS mf_playback_views (
  session INTEGER PRIMARY KEY REFERENCES mf_sessions(id) ON DELETE CASCADE,
  view_id INTEGER NOT NULL, series_id TEXT, season INTEGER, episode INTEGER, episode_end INTEGER
);
CREATE INDEX IF NOT EXISTS mf_playback_views_chain ON mf_playback_views(view_id);
CREATE INDEX IF NOT EXISTS mf_playback_event_time ON mf_events(session,stamp);
CREATE TABLE IF NOT EXISTS mf_playback_details (
  event INTEGER PRIMARY KEY REFERENCES mf_events(id) ON DELETE CASCADE,
  client_version TEXT, source_width INTEGER, source_height INTEGER, source_channels INTEGER,
  output_video TEXT, output_audio TEXT, output_width INTEGER, output_height INTEGER, output_channels INTEGER
);
