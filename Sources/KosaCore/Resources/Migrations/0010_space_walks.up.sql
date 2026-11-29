-- T-012 (D-6 b): an owner-started, read-only measurement of top-level folders.
-- Sizes only. Nothing here is ever a cleanup target: no row of these tables is
-- referenced by cleanup_targets, and the walk never writes that table.
CREATE TABLE space_walks (
  id          TEXT PRIMARY KEY,
  status      TEXT NOT NULL CHECK (status IN ('running','succeeded','cancelled','failed')),
  progress    TEXT,
  total_bytes INTEGER,
  started_at  TEXT NOT NULL,
  finished_at TEXT
);
CREATE UNIQUE INDEX space_walks_one_running ON space_walks(status) WHERE status = 'running';
CREATE TABLE space_walk_entries (
  id        TEXT PRIMARY KEY,
  walk_id   TEXT NOT NULL REFERENCES space_walks(id),
  display   TEXT NOT NULL,
  bytes     INTEGER NOT NULL CHECK (bytes >= 0),
  files     INTEGER NOT NULL DEFAULT 0,
  dataless  INTEGER NOT NULL DEFAULT 0,
  denied    INTEGER NOT NULL DEFAULT 0,
  truncated INTEGER NOT NULL DEFAULT 0 CHECK (truncated IN (0,1)),
  UNIQUE (walk_id, display)
);
