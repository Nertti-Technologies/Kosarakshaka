-- T-011: local snapshots seen at each scan (listed only; never deleted).
-- snapshot_state on the scan: 'listed' (the list below is complete, possibly
-- empty) or 'unknown' (the list could not be read). Never read an empty list
-- as "none" unless the state is 'listed'.
ALTER TABLE cleanup_scans ADD COLUMN snapshot_state TEXT CHECK (snapshot_state IS NULL OR snapshot_state IN ('listed','unknown'));
CREATE TABLE snapshot_observations (
  id            TEXT PRIMARY KEY,
  scan_id       TEXT NOT NULL REFERENCES cleanup_scans(id),
  observed_at   TEXT NOT NULL,
  name          TEXT NOT NULL,
  snapshot_date TEXT,
  creator       TEXT NOT NULL,
  bytes         INTEGER CHECK (bytes IS NULL OR bytes >= 0),
  UNIQUE (scan_id, name)
);
