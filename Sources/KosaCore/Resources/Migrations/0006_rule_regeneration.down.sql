DROP TRIGGER safety_rules_frozen;
CREATE TRIGGER safety_rules_frozen BEFORE UPDATE OF classification, root_template, match_kind, match_value, cleanup_argv ON safety_rules
  WHEN EXISTS (SELECT 1 FROM cleanup_targets WHERE rule_id = OLD.id)
  BEGIN SELECT RAISE(ABORT, 'rules in use are immutable; add a new version'); END;
ALTER TABLE safety_rules DROP COLUMN cost_hint;
ALTER TABLE safety_rules DROP COLUMN regenerates_on;
