WITH candidates AS (
 SELECT p.provider,p.external_id,i.kind,min(i.title) exampleTitle,count(DISTINCT i.item) logicalItems,
 count(DISTINCT f.file_key) distinctFiles
 FROM mf_catalog_ids p JOIN mf_cat_current i ON i.item=p.item
 JOIN mf_files f ON f.snapshot=p.snapshot AND f.item=i.item
 WHERE p.snapshot=$snapshot AND i.kind IN ('Movie','Episode')
 GROUP BY p.provider,p.external_id,i.kind HAVING count(DISTINCT i.item)>1 AND count(DISTINCT f.file_key)>1
 ORDER BY logicalItems DESC,p.provider,p.external_id,i.kind LIMIT 51
)
SELECT c.*,(
 SELECT group_concat(item,',') FROM (
  SELECT x.item FROM mf_catalog_ids x JOIN mf_cat_current i ON i.item=x.item
  WHERE x.snapshot=$snapshot AND x.provider=c.provider AND x.external_id=c.external_id AND i.kind=c.kind
   AND EXISTS(SELECT 1 FROM mf_files f WHERE f.snapshot=x.snapshot AND f.item=x.item)
  ORDER BY x.item LIMIT 20
 )
) itemIds FROM candidates c ORDER BY logicalItems DESC,c.provider,c.external_id,c.kind;
