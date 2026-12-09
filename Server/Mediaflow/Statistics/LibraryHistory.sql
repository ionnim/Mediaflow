WITH saved AS (
    SELECT x.library,r.stamp,r.facts,
        row_number() OVER (PARTITION BY x.library,r.stamp/86400000 ORDER BY r.stamp DESC,r.origin_id) latest
    FROM mf_import_tracearr_library r
    JOIN mf_history_roots x ON x.library=replace(lower(r.library),'-','')
    WHERE r.origin_server=$origin AND r.stamp<$until
), native_runs AS (
    SELECT r.library,r.snapshot stamp,
        row_number() OVER (PARTITION BY r.library,r.snapshot/86400000 ORDER BY r.snapshot DESC) latest
    FROM mf_catalog_roots r JOIN mf_history_roots x USING(library)
    JOIN mf_snapshots s ON s.id=r.snapshot
    WHERE s.finished IS NOT NULL AND s.capped=0 AND s.id<$until
), native_files AS (
    SELECT m.library,m.snapshot stamp,f.file_key,max(f.bytes) bytes
    FROM native_runs r JOIN mf_catalog_membership m ON m.library=r.library AND m.snapshot=r.stamp
    JOIN mf_files f USING(snapshot,item)
    WHERE r.latest=1 GROUP BY m.library,m.snapshot,f.file_key
), native_sizes AS (
    SELECT library,stamp,count(*) versions,sum(bytes) total FROM native_files GROUP BY library,stamp
), samples AS (
    SELECT r.library,r.stamp,
        (SELECT count(*) FROM mf_catalog_membership m WHERE m.snapshot=r.stamp AND m.library=r.library) items,
        coalesce(n.versions,0) versions,n.total bytes
    FROM native_runs r LEFT JOIN native_sizes n USING(library,stamp) WHERE latest=1
    UNION ALL
    SELECT s.library,s.stamp,json_extract(s.facts,'$.item_count'),
        json_extract(s.facts,'$.version_count'),json_extract(s.facts,'$.total_size')
    FROM saved s WHERE s.latest=1 AND NOT EXISTS (
        SELECT 1 FROM native_runs n WHERE n.library=s.library AND n.stamp/86400000=s.stamp/86400000
    )
)
SELECT s.library libraryId,x.name,s.stamp,s.items,s.versions,s.bytes
FROM samples s JOIN mf_history_roots x USING(library) ORDER BY s.stamp,s.library;
