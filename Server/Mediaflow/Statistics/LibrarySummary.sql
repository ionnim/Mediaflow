-- Logical items belong to each of their libraries. Shared files and missing-source counts
-- have a single owner, so summing the rows cannot inflate known storage or unknown sizes.
WITH counts AS (
 SELECT m.library,count(*) items FROM mf_catalog_membership m JOIN mf_cat_current i USING(item)
 WHERE m.snapshot=$snapshot GROUP BY m.library
), missing AS (
 SELECT i.library,count(*) items FROM mf_cat_current i WHERE NOT EXISTS (
    SELECT 1 FROM mf_files f WHERE f.snapshot=$snapshot AND f.item=i.item)
 GROUP BY i.library
), sizes AS (
 SELECT library,count(*) versions,count(bytes) known,sum(bytes) total FROM mf_cat_files GROUP BY library
)
SELECT r.library libraryId,r.name,r.type,coalesce(c.items,0) items,coalesce(z.versions,0) fileVersions,
       coalesce(z.known,0) knownSizes,CASE WHEN coalesce(c.items,0)=0 THEN 0 ELSE z.total END knownBytes,
       coalesce(m.items,0) itemsWithoutSources
FROM mf_catalog_roots r JOIN mf_cat_roots a USING(library)
LEFT JOIN counts c USING(library) LEFT JOIN sizes z USING(library) LEFT JOIN missing m USING(library)
WHERE r.snapshot=$snapshot ORDER BY r.name,r.library;
