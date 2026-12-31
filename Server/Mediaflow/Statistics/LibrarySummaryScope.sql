-- Apply the app's media exclusions before assigning a shared file to its first visible library.
DELETE FROM mf_cat_roots WHERE library IN (
 SELECT library FROM mf_catalog_roots WHERE snapshot=$snapshot AND lower(type) IN
    ('music','audio','musicalbum','musicartist','musicvideo','musicvideos','musicgenre'));
DELETE FROM mf_cat_visible WHERE item IN (
 SELECT item FROM mf_catalog_items WHERE snapshot=$snapshot AND lower(kind) IN
    ('music','audio','musicalbum','musicartist','musicvideo','musicvideos','musicgenre'));
