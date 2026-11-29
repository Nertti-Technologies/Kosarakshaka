-- What each scan could and could not look at, one row per location (rule root
-- or project folder). Without it a location macOS refused simply has no
-- targets, and "not scanned" reads as "empty".
-- state: scanned | not_scanned_fda (macOS privacy control, EPERM: Full Disk
-- Access or a Files and Folders permission would allow it) | not_readable
-- (ordinary permissions, EACCES) | missing | partial (some folders inside were
-- refused; denied_count says how many) | skipped_cloud | skipped_git.
CREATE TABLE scan_coverage (
  scan_id      TEXT NOT NULL REFERENCES cleanup_scans(id) ON DELETE CASCADE,
  rule_key     TEXT NOT NULL,
  rule_version INTEGER NOT NULL DEFAULT 0,
  root_display TEXT NOT NULL,
  state        TEXT NOT NULL CHECK (state IN ('scanned','not_scanned_fda','not_readable','missing','partial','skipped_cloud','skipped_git')),
  denied_count INTEGER NOT NULL DEFAULT 0 CHECK (denied_count >= 0),
  note         TEXT,
  PRIMARY KEY (scan_id, rule_key, root_display)
);
