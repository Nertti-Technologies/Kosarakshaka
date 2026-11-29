-- T-016: per-project build folders.
-- project_root: the folder holding the sentinel file (Package.swift, Cargo.toml,
--   package.json…); targets of one project share it (the map draws them as one
--   tributary). NULL for targets that are not project build output.
-- project_last_activity: the newest change in that project outside the build
--   folder and .git (ISO 8601), for the "untouched for N days" filter.
ALTER TABLE cleanup_targets ADD COLUMN project_root TEXT;
ALTER TABLE cleanup_targets ADD COLUMN project_last_activity TEXT;
