-- Kośarakṣaka schema v1. Instants are UTC ISO-8601 text ("…Z"); rows shown as
-- local dates also keep the IANA zone they were created in (tz_name).
-- The database lives in the owner's ~/Library/Application Support: the macOS
-- account is the ownership boundary, so rows carry no user column.

CREATE TABLE settings (
  id                INTEGER PRIMARY KEY CHECK (id = 1),
  explanation_level TEXT NOT NULL DEFAULT 'detailed' CHECK (explanation_level IN ('plain','detailed','raw')),
  project_roots     TEXT NOT NULL DEFAULT '["~/Code"]',
  integration_ref   TEXT NOT NULL DEFAULT 'origin/main' CHECK (length(integration_ref) BETWEEN 1 AND 200),
  lake_threshold_gb REAL NOT NULL DEFAULT 5 CHECK (lake_threshold_gb BETWEEN 0.5 AND 500),
  tz_name           TEXT NOT NULL DEFAULT 'UTC',
  updated_at        TEXT NOT NULL
);

-- Versioned, global rules. Never edited in place once used (see trigger).
CREATE TABLE safety_rules (
  id             TEXT PRIMARY KEY,
  rule_key       TEXT NOT NULL,
  version        INTEGER NOT NULL CHECK (version >= 1),
  category       TEXT NOT NULL CHECK (category IN ('build_artifact','package_cache','dev_tool','single_file','protected')),
  owner_tool     TEXT NOT NULL,
  root_template  TEXT NOT NULL,
  match_kind     TEXT NOT NULL CHECK (match_kind IN ('root','children','sentinel','files','tool')),
  match_value    TEXT,
  classification TEXT NOT NULL CHECK (classification IN ('safe','review','protected')),
  confidence     TEXT NOT NULL CHECK (confidence IN ('high','medium','low')),
  cleanup_argv   TEXT,
  explanation    TEXT NOT NULL,
  active         INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0,1)),
  created_at     TEXT NOT NULL,
  UNIQUE (rule_key, version)
);

CREATE TABLE cleanup_scans (
  id              TEXT PRIMARY KEY,
  kind            TEXT NOT NULL CHECK (kind IN ('cache','worktree')),
  trigger         TEXT NOT NULL DEFAULT 'user' CHECK (trigger IN ('user','scheduled')),
  status          TEXT NOT NULL CHECK (status IN ('queued','running','succeeded','failed','interrupted','archived')),
  scope           TEXT NOT NULL,
  rules_digest    TEXT,
  volume_free     INTEGER,
  volume_total    INTEGER,
  progress        TEXT,
  idempotency_key TEXT NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 8 AND 64),
  error_code      TEXT,
  error_message   TEXT,
  created_at      TEXT NOT NULL,
  started_at      TEXT,
  finished_at     TEXT,
  archived_at     TEXT,
  tz_name         TEXT NOT NULL DEFAULT 'UTC'
);
-- One active scan at a time, enforced here rather than by a disabled button.
-- NOTE (coupling): the kosa-monitor helper relies on this index to back off
-- while the owner's own scan runs (see Sources/Monitor/main.swift).
CREATE UNIQUE INDEX cleanup_scans_one_active ON cleanup_scans((1)) WHERE status IN ('queued','running');
CREATE INDEX cleanup_scans_recent ON cleanup_scans(kind, created_at DESC);

CREATE TABLE cleanup_targets (
  id             TEXT PRIMARY KEY,
  scan_id        TEXT NOT NULL REFERENCES cleanup_scans(id) ON DELETE CASCADE,
  rule_id        TEXT REFERENCES safety_rules(id),
  target_type    TEXT NOT NULL CHECK (target_type IN ('path','tool')),
  canonical_path TEXT NOT NULL,
  display_path   TEXT NOT NULL,
  allowed_root   TEXT NOT NULL,
  category       TEXT NOT NULL,
  owner_tool     TEXT NOT NULL,
  classification TEXT NOT NULL CHECK (classification IN ('safe','review','protected')),
  confidence     TEXT NOT NULL CHECK (confidence IN ('high','medium','low')),
  reason_code    TEXT NOT NULL,
  explanation    TEXT NOT NULL,
  is_single_file INTEGER NOT NULL DEFAULT 0 CHECK (is_single_file IN (0,1)),
  size_bytes_est INTEGER NOT NULL DEFAULT 0 CHECK (size_bytes_est >= 0),
  file_count     INTEGER NOT NULL DEFAULT 0,
  newest_mtime   TEXT,
  link_target    TEXT,
  selected       INTEGER NOT NULL DEFAULT 0 CHECK (selected IN (0,1)),
  created_at     TEXT NOT NULL,
  UNIQUE (scan_id, canonical_path),
  CHECK (selected = 0 OR classification <> 'protected')
);
CREATE INDEX cleanup_targets_by_group ON cleanup_targets(scan_id, category, classification);
CREATE INDEX cleanup_targets_by_size ON cleanup_targets(scan_id, size_bytes_est DESC);

CREATE TABLE worktree_audits (
  id              TEXT PRIMARY KEY,
  scan_id         TEXT NOT NULL REFERENCES cleanup_scans(id) ON DELETE CASCADE,
  repo_path       TEXT NOT NULL,
  worktree_path   TEXT NOT NULL,
  is_main         INTEGER NOT NULL CHECK (is_main IN (0,1)),
  branch          TEXT,
  head_sha        TEXT,
  integration_ref TEXT NOT NULL,
  integration_sha TEXT,
  dirty_tracked   INTEGER NOT NULL DEFAULT 0,
  untracked_count INTEGER NOT NULL DEFAULT 0,
  ahead_count     INTEGER,
  upstream        TEXT,
  merged          INTEGER CHECK (merged IN (0,1)),
  locked          INTEGER NOT NULL DEFAULT 0 CHECK (locked IN (0,1)),
  size_bytes_est  INTEGER NOT NULL DEFAULT 0,
  verdict         TEXT NOT NULL CHECK (verdict IN ('removable','preserved')),
  reasons         TEXT NOT NULL,
  status          TEXT NOT NULL DEFAULT 'audited' CHECK (status IN ('audited','removed','removal_failed','stale')),
  audited_at      TEXT NOT NULL,
  UNIQUE (scan_id, worktree_path),
  CHECK (verdict = 'preserved' OR (dirty_tracked = 0 AND untracked_count = 0 AND ahead_count = 0 AND merged = 1
                                   AND is_main = 0 AND branch IS NOT NULL AND locked = 0))
);

CREATE TABLE cleanup_runs (
  id              TEXT PRIMARY KEY,
  scan_id         TEXT NOT NULL REFERENCES cleanup_scans(id),
  kind            TEXT NOT NULL CHECK (kind IN ('cache','worktree')),
  status          TEXT NOT NULL CHECK (status IN ('draft','confirmed','running','succeeded','partial','failed','interrupted','expired','cancelled')),
  plan_hash       TEXT NOT NULL,
  idempotency_key TEXT NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 8 AND 64),
  estimated_bytes INTEGER NOT NULL DEFAULT 0,
  free_before     INTEGER,
  free_after      INTEGER,
  verified_bytes  INTEGER,
  stop_requested  INTEGER NOT NULL DEFAULT 0,
  created_at      TEXT NOT NULL,
  confirmed_at    TEXT,
  started_at      TEXT,
  finished_at     TEXT,
  tz_name         TEXT NOT NULL DEFAULT 'UTC'
);
CREATE UNIQUE INDEX cleanup_runs_one_active ON cleanup_runs((1)) WHERE status IN ('confirmed','running');
CREATE INDEX cleanup_runs_recent ON cleanup_runs(created_at DESC);

CREATE TABLE cleanup_run_items (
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

CREATE TABLE audit_events (
  id             INTEGER PRIMARY KEY,
  correlation_id TEXT NOT NULL,
  event          TEXT NOT NULL,
  subject_type   TEXT,
  subject_id     TEXT,
  detail         TEXT,
  created_at     TEXT NOT NULL
);
CREATE TRIGGER audit_events_no_update BEFORE UPDATE ON audit_events BEGIN SELECT RAISE(ABORT, 'audit_events is append-only'); END;
CREATE TRIGGER audit_events_no_delete BEFORE DELETE ON audit_events WHEN (SELECT COUNT(*) FROM settings) > 0
  BEGIN SELECT RAISE(ABORT, 'audit_events is append-only'); END;

CREATE TRIGGER run_items_outcome_final BEFORE UPDATE OF outcome ON cleanup_run_items
  WHEN OLD.outcome IN ('removed','skipped','failed')
  BEGIN SELECT RAISE(ABORT, 'a recorded outcome is final'); END;

CREATE TRIGGER safety_rules_frozen BEFORE UPDATE OF classification, root_template, match_kind, match_value, cleanup_argv ON safety_rules
  WHEN EXISTS (SELECT 1 FROM cleanup_targets WHERE rule_id = OLD.id)
  BEGIN SELECT RAISE(ABORT, 'rules in use are immutable; add a new version'); END;

CREATE TABLE startup_items (
  id          TEXT PRIMARY KEY,
  audit_id    TEXT NOT NULL,
  domain      TEXT NOT NULL CHECK (domain IN ('user_agent','global_agent','daemon','login_item')),
  label       TEXT NOT NULL,
  plist_path  TEXT,
  program     TEXT,
  signer      TEXT,
  loaded      INTEGER NOT NULL DEFAULT 0,
  disabled    INTEGER NOT NULL DEFAULT 0,
  actionable  INTEGER NOT NULL DEFAULT 0,
  observed_at TEXT NOT NULL,
  UNIQUE (audit_id, label, domain)
);

CREATE TABLE optimization_changes (
  id                TEXT PRIMARY KEY,
  kind              TEXT NOT NULL CHECK (kind IN ('launchd_disable','launchd_enable','tm_exclude','tm_include','spotlight_exclude','spotlight_include')),
  subject           TEXT NOT NULL,
  argv              TEXT,
  outcome           TEXT NOT NULL CHECK (outcome IN ('applied','failed','skipped')),
  error_message     TEXT,
  reverts_change_id TEXT REFERENCES optimization_changes(id),
  verified_state    TEXT,
  idempotency_key   TEXT NOT NULL UNIQUE,
  created_at        TEXT NOT NULL
);
CREATE INDEX optimization_changes_subject ON optimization_changes(subject, created_at DESC);
CREATE TRIGGER optimization_changes_no_update BEFORE UPDATE ON optimization_changes BEGIN SELECT RAISE(ABORT, 'optimization_changes is append-only'); END;

CREATE TABLE monitor_settings (
  id                 INTEGER PRIMARY KEY CHECK (id = 1),
  enabled            INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0,1)),
  interval_minutes   INTEGER NOT NULL DEFAULT 360 CHECK (interval_minutes BETWEEN 60 AND 10080),
  low_space_bytes    INTEGER NOT NULL DEFAULT 25000000000 CHECK (low_space_bytes >= 0),
  quiet_start        TEXT NOT NULL DEFAULT '22:00' CHECK (quiet_start GLOB '[0-2][0-9]:[0-5][0-9]'),
  quiet_end          TEXT NOT NULL DEFAULT '07:00' CHECK (quiet_end GLOB '[0-2][0-9]:[0-5][0-9]'),
  tz_name            TEXT NOT NULL DEFAULT 'UTC',
  armed              INTEGER NOT NULL DEFAULT 1 CHECK (armed IN (0,1)),
  updated_at         TEXT NOT NULL
);

CREATE TABLE monitor_runs (
  id            TEXT PRIMARY KEY,
  slot_key      TEXT NOT NULL UNIQUE,
  trigger       TEXT NOT NULL CHECK (trigger IN ('schedule','manual')),
  status        TEXT NOT NULL CHECK (status IN ('pending','running','succeeded','failed','retrying','skipped')),
  attempt       INTEGER NOT NULL DEFAULT 1,
  next_retry_at TEXT,
  free_bytes    INTEGER,
  scan_id       TEXT REFERENCES cleanup_scans(id) ON DELETE SET NULL,
  notified_at   TEXT,
  error_code    TEXT,
  error_message TEXT,
  created_at    TEXT NOT NULL,
  finished_at   TEXT
);
CREATE INDEX monitor_runs_recent ON monitor_runs(created_at DESC);
