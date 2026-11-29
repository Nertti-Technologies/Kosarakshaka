-- Which free-space figure a row's free_before / free_after / volume_free hold.
-- 'important_usage': volumeAvailableCapacityForImportantUsage, which counts
--   space macOS might purge (caches, local snapshots) as free. Rows written
--   before this migration hold it, so their deltas can include purges that
--   happened during the run, or miss space freed into purgeable.
-- 'available': volumeAvailableCapacity, the space free now. Every new row
--   writes it explicitly (Cleanup.createDraft, Worktrees.remove, Scanner.create).
-- COUPLING: the History and report views label 'important_usage' rows as
-- measured with the earlier method; keep the two values in step with them.
ALTER TABLE cleanup_runs  ADD COLUMN free_metric TEXT NOT NULL DEFAULT 'important_usage' CHECK (free_metric IN ('important_usage','available'));
ALTER TABLE cleanup_scans ADD COLUMN free_metric TEXT NOT NULL DEFAULT 'important_usage' CHECK (free_metric IN ('important_usage','available'));
