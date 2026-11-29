#!/bin/sh
# Refuses an app built with the test hooks (the Profile configuration, T-088).
# COUPLED: project.yml writes KosaTestHooks = YES into Info.plist only in the
# Profile configuration; keep the key name in step with it.
#   scripts/check-no-test-hooks.sh path/to/Kosarakshaka.app
set -eu
APP="$1"
PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "Not an app bundle: $APP" >&2; exit 2; }
VALUE=$(/usr/libexec/PlistBuddy -c 'Print :KosaTestHooks' "$PLIST" 2>/dev/null || true)
if [ -n "$VALUE" ]; then
  echo "Refusing $APP: it was built with test hooks (Profile configuration). Build Release instead." >&2
  exit 1
fi
echo "No test hooks in $APP."
