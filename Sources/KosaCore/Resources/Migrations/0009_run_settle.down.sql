DROP INDEX run_remeasures_due;
DROP TABLE run_remeasures;
ALTER TABLE cleanup_runs DROP COLUMN free_delta_now;
ALTER TABLE cleanup_runs DROP COLUMN removed_bytes;
