-- Cached and synchronous reports must agree on which inventory is ready to publish.
SELECT s.id,s.capped FROM mf_snapshots s JOIN mf_catalog_runs r ON r.snapshot=s.id
WHERE s.finished IS NOT NULL AND s.id<$until ORDER BY s.id DESC LIMIT 1;
