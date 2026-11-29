-- Back to the earlier schema. A held item becomes 'skipped' with reason
-- 'held' (the earlier schema cannot say "held"); the files stay where they
-- are in the holding area.
DROP TABLE holding_items;
CREATE TABLE cleanup_run_items_old (
  id                TEXT PRIMARY KEY,
  run_id            TEXT NOT NULL REFERENCES cleanup_runs(id) ON DELETE CASCADE,
  position          INTEGER NOT NULL,
  target_id         TEXT REFERENCES cleanup_targets(id),
  worktree_audit_id TEXT REFERENCES worktree_audits(id),
  path              TEXT NOT NULL,
  display_path      TEXT NOT NULL,
  action            TEXT NOT NULL CHECK (action IN ('tool_command','remove_tree','remove_file','git_worktree_remove')),
  argv              TEXT,
  group_key         TEXT NOT NULL,
  estimated_bytes   INTEGER NOT NULL DEFAULT 0,
  outcome           TEXT NOT NULL DEFAULT 'pending' CHECK (outcome IN ('pending','running','removed','skipped','failed')),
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
INSERT INTO cleanup_run_items_old
  SELECT id, run_id, position, target_id, worktree_audit_id, path, display_path,
         CASE action WHEN 'hold' THEN 'remove_tree' ELSE action END, argv, group_key, estimated_bytes,
         CASE outcome WHEN 'held' THEN 'skipped' ELSE outcome END,
         CASE outcome WHEN 'held' THEN 'held' ELSE skip_reason END,
         error_code, error_message, note, bytes_before, bytes_after, head_sha, branch, started_at, finished_at
  FROM cleanup_run_items;
DROP TRIGGER run_items_outcome_final;
DROP TABLE cleanup_run_items;
ALTER TABLE cleanup_run_items_old RENAME TO cleanup_run_items;
CREATE TRIGGER run_items_outcome_final BEFORE UPDATE OF outcome ON cleanup_run_items
  WHEN OLD.outcome IN ('removed','skipped','failed')
  BEGIN SELECT RAISE(ABORT, 'a recorded outcome is final'); END;
