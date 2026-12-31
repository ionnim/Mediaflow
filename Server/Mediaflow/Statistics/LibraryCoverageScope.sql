-- Coverage never needs file ownership, quality, provider IDs, titles or historical snapshots.
DROP TABLE IF EXISTS temp.mf_cat_current;
CREATE TEMP TABLE mf_cat_current(item TEXT PRIMARY KEY,kind TEXT NOT NULL,series_id TEXT);
INSERT INTO mf_cat_current
 SELECT i.item,i.kind,i.series_id FROM mf_catalog_items i JOIN mf_cat_visible v USING(item)
 WHERE i.snapshot=$snapshot AND EXISTS (
    SELECT 1 FROM mf_catalog_membership m JOIN mf_cat_roots r USING(library)
    WHERE m.snapshot=i.snapshot AND m.item=i.item);
