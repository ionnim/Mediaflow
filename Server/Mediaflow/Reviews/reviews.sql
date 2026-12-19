CREATE TABLE IF NOT EXISTS mf_reviews (
    ordinal INTEGER PRIMARY KEY,
    item_id TEXT NOT NULL, author_id TEXT NOT NULL,
    content TEXT NOT NULL, rating REAL CHECK (rating BETWEEN 0.5 AND 5),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL, updated_ms INTEGER NOT NULL,
    revision TEXT NOT NULL, shared INTEGER NOT NULL, in_feed INTEGER NOT NULL,
    source TEXT NOT NULL,
    is_spoiler INTEGER NOT NULL DEFAULT 0,
    UNIQUE(item_id, author_id)
);
CREATE INDEX IF NOT EXISTS mf_reviews_title ON mf_reviews(item_id,updated_ms DESC,ordinal DESC);
CREATE INDEX IF NOT EXISTS mf_reviews_recent ON mf_reviews(updated_ms DESC, ordinal DESC);
CREATE INDEX IF NOT EXISTS mf_reviews_personal ON mf_reviews(author_id, updated_ms DESC, ordinal DESC);
CREATE INDEX IF NOT EXISTS mf_reviews_ratings ON mf_reviews(item_id,author_id,shared,rating) WHERE rating IS NOT NULL;
CREATE TABLE IF NOT EXISTS mf_review_imports (
    server_id TEXT NOT NULL, source_key TEXT NOT NULL, digest TEXT NOT NULL,
    PRIMARY KEY(server_id, source_key)
);
CREATE TABLE IF NOT EXISTS mf_enhanced_review_sync (
    source_key TEXT PRIMARY KEY, item_id TEXT NOT NULL, author_id TEXT NOT NULL,
    revision TEXT, UNIQUE(item_id, author_id)
);
CREATE TABLE IF NOT EXISTS mf_enhanced_review_policy (
    id INTEGER PRIMARY KEY CHECK(id=1), file_length INTEGER NOT NULL, file_write_ticks INTEGER NOT NULL,
    shared INTEGER NOT NULL, in_feed INTEGER NOT NULL, hide_hidden INTEGER NOT NULL, hide_disabled INTEGER NOT NULL
);
