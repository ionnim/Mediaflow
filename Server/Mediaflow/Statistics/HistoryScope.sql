-- Only the names of already-authorized items are available in paged history.
-- Other reports prepare the same item-ID scope directly from ViewerAccess.
DROP TABLE IF EXISTS temp.mf_visible;
CREATE TEMP TABLE mf_visible(item TEXT PRIMARY KEY);
INSERT INTO mf_visible SELECT item FROM mf_history_items WHERE item_type NOT IN ('Audio','MusicVideo');
