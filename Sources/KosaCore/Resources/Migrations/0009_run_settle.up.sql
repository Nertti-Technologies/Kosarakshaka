-- T-014: two numbers per cleanup, and a re-measure once the space has settled.
-- removed_bytes: what the removed files held (sum of each item's measured bytes).
-- free_delta_now: free space after minus before, measured as the run ended.
-- They differ when snapshots, clones, open files or macOS's own purge timing
-- keep space in use. run_remeasures measures free space again later.
--
-- COUPLED (no visible seam): the app (Remeasure.swift) and the background agent
-- (Monitor.tick) may both complete these rows through this database. The
-- UNIQUE (run_id, label) constraint and the status = 'pending' guard on every
-- update make the race harmless: whichever measures first writes; the other
-- changes nothing. Keep both guards if this table changes.
ALTER TABLE cleanup_runs ADD COLUMN removed_bytes INTEGER CHECK (removed_bytes IS NULL OR removed_bytes >= 0);
ALTER TABLE cleanup_runs ADD COLUMN free_delta_now INTEGER;
CREATE TABLE run_remeasures (
  id          TEXT PRIMARY KEY,
  run_id      TEXT NOT NULL REFERENCES cleanup_runs(id),
  label       TEXT NOT NULL CHECK (label IN ('settle_short','settle_day')),
  due_at      TEXT NOT NULL,
  measured_at TEXT,
  free_bytes  INTEGER,
  status      TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','done','skipped')),
  UNIQUE (run_id, label),
  CHECK (status <> 'done' OR (measured_at IS NOT NULL AND free_bytes IS NOT NULL))
);
CREATE INDEX run_remeasures_due ON run_remeasures(status, due_at);
