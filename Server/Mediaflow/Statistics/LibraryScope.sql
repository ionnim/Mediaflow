DROP TABLE IF EXISTS temp.mf_cat_current;
CREATE TEMP TABLE mf_cat_current AS
WITH candidates AS (
 SELECT i.*, m.library,r.name root_name,
   row_number() OVER(PARTITION BY i.item ORDER BY r.name,m.library) owner
 FROM mf_catalog_items i JOIN mf_cat_visible v ON v.item=i.item
 JOIN mf_catalog_membership m USING(snapshot,item) JOIN mf_catalog_roots r USING(snapshot,library)
 JOIN mf_cat_roots allowed ON allowed.library=m.library WHERE i.snapshot=$snapshot
) SELECT item,title,kind,added,series_id,season,episode,library,root_name FROM candidates WHERE owner=1;
CREATE UNIQUE INDEX temp.mf_cat_current_item ON mf_cat_current(item);

DROP TABLE IF EXISTS temp.mf_cat_files;
CREATE TEMP TABLE mf_cat_files AS
WITH candidates AS (
 SELECT f.file_key,f.item,i.library,f.bytes,f.video,f.audio,q.width,q.height,q.channels,
   row_number() OVER(PARTITION BY f.file_key ORDER BY i.root_name,i.library,i.item) owner,
   max(f.bytes) OVER(PARTITION BY f.file_key) known_size
 FROM mf_files f JOIN mf_cat_current i ON i.item=f.item
 JOIN mf_catalog_quality q USING(snapshot,item,file_key) WHERE f.snapshot=$snapshot
) SELECT file_key,item,library,known_size bytes,video,audio,width,height,channels FROM candidates WHERE owner=1;
