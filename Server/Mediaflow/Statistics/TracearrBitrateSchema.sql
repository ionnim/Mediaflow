CREATE TABLE IF NOT EXISTS mf_import_tracearr_bitrate (
  source TEXT NOT NULL DEFAULT 'tracearr' CHECK(source='tracearr'),
  origin_server TEXT NOT NULL, origin_id TEXT NOT NULL,
  bitrate_kbps INTEGER NOT NULL CHECK(bitrate_kbps > 0),
  PRIMARY KEY(source,origin_server,origin_id),
  FOREIGN KEY(source,origin_server,origin_id) REFERENCES mf_import_history(source,origin_server,origin_id) ON DELETE CASCADE
);
