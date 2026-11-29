-- T-044: when the owner finished (or skipped) the welcome window.
ALTER TABLE settings ADD COLUMN onboarded_at TEXT;
