-- Files under a target that are kept only in iCloud or another File Provider
-- (dataless: full size reported, ~3 KB on disk, contents downloaded on read).
-- Deleting one deletes it from the cloud, so a target with any is protected
-- (reason_code 'cloud_placeholder'); the existing CHECK then refuses selection.
ALTER TABLE cleanup_targets ADD COLUMN dataless_files INTEGER NOT NULL DEFAULT 0 CHECK (dataless_files >= 0);
