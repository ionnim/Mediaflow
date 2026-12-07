CREATE TABLE IF NOT EXISTS mf_delivery_receipts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    receipt TEXT NOT NULL UNIQUE,
    stamp INTEGER NOT NULL,
    viewer TEXT NOT NULL,
    item TEXT NOT NULL,
    kind TEXT NOT NULL,
    play_session INTEGER,
    origin_status INTEGER NOT NULL,
    expected_body INTEGER,
    range_start INTEGER,
    range_end INTEGER,
    resource_bytes INTEGER,
    measured_bytes INTEGER,
    downstream_status INTEGER,
    response_completed INTEGER,
    elapsed_ms INTEGER
);
CREATE INDEX IF NOT EXISTS mf_delivery_time ON mf_delivery_receipts(stamp,item);
CREATE INDEX IF NOT EXISTS mf_delivery_viewer_time ON mf_delivery_receipts(viewer,stamp,item);
