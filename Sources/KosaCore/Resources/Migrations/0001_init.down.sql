-- Rolls back 0001. Destroys every table it created; Migrator backs up first.
DROP TABLE IF EXISTS monitor_runs;
DROP TABLE IF EXISTS monitor_settings;
DROP TRIGGER IF EXISTS optimization_changes_no_update;
DROP TABLE IF EXISTS optimization_changes;
DROP TABLE IF EXISTS startup_items;
DROP TRIGGER IF EXISTS safety_rules_frozen;
DROP TRIGGER IF EXISTS run_items_outcome_final;
DROP TRIGGER IF EXISTS audit_events_no_delete;
DROP TRIGGER IF EXISTS audit_events_no_update;
DROP TABLE IF EXISTS audit_events;
DROP TABLE IF EXISTS cleanup_run_items;
DROP TABLE IF EXISTS cleanup_runs;
DROP TABLE IF EXISTS worktree_audits;
DROP TABLE IF EXISTS cleanup_targets;
DROP TABLE IF EXISTS cleanup_scans;
DROP TABLE IF EXISTS safety_rules;
DROP TABLE IF EXISTS settings;
