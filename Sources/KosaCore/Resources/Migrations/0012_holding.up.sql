-- T-040 (D-3 c): review items are held (renamed into a holding area on the
-- same volume) instead of deleted, and can be restored. Nothing is purged
-- without the owner confirming (Holding.purge asks for authentication).
-- cleanup_run_items is rebuilt to allow action 'hold' and outcome 'held'
-- (SQLite cannot change a CHECK). The backup taken before every migration
-- (Migrator.backup) covers this step.
CREATE TABLE cleanup_run_items_new (
  id                TEXT PRIMARY KEY,
  run_id            TEXT NOT NULL REFERENCES cleanup_runs(id) ON DELETE CASCADE,
  position          INTEGER NOT NULL,
  target_id         TEXT REFERENCES cleanup_targets(id),
  worktree_audit_id TEXT REFERENCES worktree_audits(id),
  path              TEXT NOT NULL,
  display_path      TEXT NOT NULL,
  action            TEXT NOT NULL CHECK (action IN ('tool_command','remove_tree','remove_file','git_worktree_remove','hold')),
  argv              TEXT,
  group_key         TEXT NOT NULL,
  estimated_bytes   INTEGER NOT NULL DEFAULT 0,
  outcome           TEXT NOT NULL DEFAULT 'pending' CHECK (outcome IN ('pending','running','removed','skipped','failed','held')),
  skip_reason       TEXT,
  error_code        TEXT,
  error_message     TEXT,
  note              TEXT,
  bytes_before      INTEGER,
  bytes_after       INTEGER,
  head_sha          TEXT,
  branch            TEXT,
  started_at        TEXT,
  finished_at       TEXT,
  CHECK ((target_id IS NULL) <> (worktree_audit_id IS NULL)),
  UNIQUE (run_id, position)
);
INSERT INTO cleanup_run_items_new SELECT * FROM cleanup_run_items;
DROP TRIGGER run_items_outcome_final;
DROP TABLE cleanup_run_items;
ALTER TABLE cleanup_run_items_new RENAME TO cleanup_run_items;
CREATE TRIGGER run_items_outcome_final BEFORE UPDATE OF outcome ON cleanup_run_items
  WHEN OLD.outcome IN ('removed','skipped','failed','held')
  BEGIN SELECT RAISE(ABORT, 'a recorded outcome is final'); END;

-- One row per held item. A run item's outcome 'held' is final; what happens
-- to the held copy afterwards (restored, purged) is recorded here.
CREATE TABLE holding_items (
  run_item_id   TEXT PRIMARY KEY REFERENCES cleanup_run_items(id),
  original_path TEXT NOT NULL,
  holding_path  TEXT NOT NULL UNIQUE,
  bytes         INTEGER NOT NULL DEFAULT 0 CHECK (bytes >= 0),
  held_at       TEXT NOT NULL,
  purge_after   TEXT NOT NULL,
  restored_at   TEXT,
  purged_at     TEXT,
  state         TEXT NOT NULL DEFAULT 'held' CHECK (state IN ('held','restored','purged','restore_failed','purge_failed')),
  note          TEXT
);
