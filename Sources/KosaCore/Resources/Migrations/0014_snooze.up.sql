-- T-062: "Snooze 1 day" on a low-space alert. No alert before this time.
ALTER TABLE monitor_settings ADD COLUMN snoozed_until TEXT;
