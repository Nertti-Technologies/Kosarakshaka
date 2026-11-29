-- T-015: what each rule promises after removal.
-- regenerates_on: when the removed data comes back ("the next build of the project").
-- cost_hint: what that costs ("a re-download").
-- COUPLED: both are part of a rule's meaning, so the frozen trigger now covers
-- them too. A rule a scan has used cannot change its promise; a new version
-- must be added (Rules.v1 does this for every rule that gained these texts).
ALTER TABLE safety_rules ADD COLUMN regenerates_on TEXT;
ALTER TABLE safety_rules ADD COLUMN cost_hint TEXT;
DROP TRIGGER safety_rules_frozen;
CREATE TRIGGER safety_rules_frozen BEFORE UPDATE OF classification, root_template, match_kind, match_value, cleanup_argv, regenerates_on, cost_hint ON safety_rules
  WHEN EXISTS (SELECT 1 FROM cleanup_targets WHERE rule_id = OLD.id)
  BEGIN SELECT RAISE(ABORT, 'rules in use are immutable; add a new version'); END;
