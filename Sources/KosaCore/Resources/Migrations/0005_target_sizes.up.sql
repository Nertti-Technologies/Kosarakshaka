-- size_bytes_est stays the upper bound (the map and selection totals use it).
-- size_bytes_low: bytes a removal certainly frees: files with several hard
--   links count only when every link is inside the target. NULL for rows
--   written before this migration.
-- hardlink_bytes: bytes of files with more than one hard link.
-- clone_shared_bytes: bytes shared with APFS clones elsewhere (NULL: not
--   measured; only rules whose files are commonly cloned are measured).
ALTER TABLE cleanup_targets ADD COLUMN size_bytes_low INTEGER CHECK (size_bytes_low IS NULL OR size_bytes_low >= 0);
ALTER TABLE cleanup_targets ADD COLUMN hardlink_bytes INTEGER NOT NULL DEFAULT 0 CHECK (hardlink_bytes >= 0);
ALTER TABLE cleanup_targets ADD COLUMN clone_shared_bytes INTEGER CHECK (clone_shared_bytes IS NULL OR clone_shared_bytes >= 0);
