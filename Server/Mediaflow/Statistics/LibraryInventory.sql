CREATE TABLE IF NOT EXISTS mf_catalog_runs (
  snapshot INTEGER PRIMARY KEY REFERENCES mf_snapshots(id) ON DELETE CASCADE,
  volume TEXT, capacity INTEGER, available INTEGER
);
CREATE TABLE IF NOT EXISTS mf_catalog_roots (
  snapshot INTEGER NOT NULL REFERENCES mf_catalog_runs(snapshot) ON DELETE CASCADE,
  library TEXT NOT NULL, name TEXT NOT NULL, type TEXT, PRIMARY KEY(snapshot,library)
);
CREATE TABLE IF NOT EXISTS mf_catalog_items (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, title TEXT NOT NULL, kind TEXT NOT NULL,
  added INTEGER, series_id TEXT, season INTEGER, episode INTEGER, PRIMARY KEY(snapshot,item),
  FOREIGN KEY(snapshot,item) REFERENCES mf_inventory(snapshot,item) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mf_catalog_membership (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, library TEXT NOT NULL, PRIMARY KEY(snapshot,item,library),
  FOREIGN KEY(snapshot,item) REFERENCES mf_catalog_items(snapshot,item) ON DELETE CASCADE,
  FOREIGN KEY(snapshot,library) REFERENCES mf_catalog_roots(snapshot,library) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS mf_catalog_member_root ON mf_catalog_membership(snapshot,library,item);
CREATE TABLE IF NOT EXISTS mf_catalog_genres (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, genre TEXT NOT NULL COLLATE NOCASE,
  PRIMARY KEY(snapshot,item,genre), FOREIGN KEY(snapshot,item) REFERENCES mf_catalog_items(snapshot,item) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mf_catalog_ids (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, provider TEXT NOT NULL, external_id TEXT NOT NULL,
  PRIMARY KEY(snapshot,item,provider), FOREIGN KEY(snapshot,item) REFERENCES mf_catalog_items(snapshot,item) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mf_catalog_quality (
  snapshot INTEGER NOT NULL, item TEXT NOT NULL, file_key TEXT NOT NULL, width INTEGER, height INTEGER, channels INTEGER,
  PRIMARY KEY(snapshot,item,file_key), FOREIGN KEY(snapshot,item,file_key) REFERENCES mf_files(snapshot,item,file_key) ON DELETE CASCADE
);
