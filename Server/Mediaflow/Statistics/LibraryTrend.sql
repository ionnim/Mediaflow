WITH samples AS (
 SELECT r.*,s.capped,row_number() OVER (PARTITION BY s.id/86400000 ORDER BY s.id DESC) latest
 FROM mf_snapshots s JOIN mf_catalog_runs r ON r.snapshot=s.id
 WHERE s.finished IS NOT NULL AND s.id >= $from AND s.id <= $snapshot
), days AS (SELECT * FROM samples WHERE latest=1), members AS (
 SELECT DISTINCT m.snapshot,m.item FROM days d JOIN mf_catalog_membership m ON m.snapshot=d.snapshot
 JOIN mf_cat_visible v ON v.item=m.item JOIN mf_cat_roots r ON r.library=m.library
), files AS (
 SELECT f.snapshot,f.file_key,max(f.bytes) bytes FROM members m JOIN mf_files f USING(snapshot,item)
 GROUP BY f.snapshot,f.file_key
), sizes AS (SELECT snapshot,count(*) versions,count(bytes) known,sum(bytes) total FROM files GROUP BY snapshot),
counts AS (
 SELECT m.snapshot,count(*) items,sum(NOT EXISTS(SELECT 1 FROM mf_files f WHERE f.snapshot=m.snapshot AND f.item=m.item)) no_sources
 FROM members m GROUP BY m.snapshot
)
SELECT d.snapshot capturedUtcMs,d.capped,coalesce(c.items,0) items,coalesce(s.versions,0) versions,
 coalesce(s.known,0) knownSizes,coalesce(c.no_sources,0) itemsWithoutSources,
 CASE WHEN coalesce(c.items,0)=0 THEN 0 ELSE s.total END knownBytes,d.volume,d.capacity capacityBytes,d.available availableBytes
FROM days d LEFT JOIN counts c USING(snapshot) LEFT JOIN sizes s USING(snapshot) ORDER BY d.snapshot;
