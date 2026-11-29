-- T-030: a rule's command may name one item ({item} in cleanup_argv), which
-- must match this anchored pattern (and is never an option, never has spaces).
-- COUPLED: part of the rule's meaning, so the frozen trigger covers it too.
ALTER TABLE safety_rules ADD COLUMN item_pattern TEXT;
DROP TRIGGER safety_rules_frozen;
CREATE TRIGGER safety_rules_frozen BEFORE UPDATE OF classification, root_template, match_kind, match_value, cleanup_argv, regenerates_on, cost_hint, item_pattern ON safety_rules
  WHEN EXISTS (SELECT 1 FROM cleanup_targets WHERE rule_id = OLD.id)
  BEGIN SELECT RAISE(ABORT, 'rules in use are immutable; add a new version'); END;
