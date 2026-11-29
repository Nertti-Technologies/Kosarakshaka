#!/bin/sh
# Builds a Developer ID–signed Release, verifies the signatures, and — when a
# notarytool keychain profile exists — notarises and staples it, then packages
# it as a signed, notarised disk image (scripts/dmg.sh).
#   scripts/release.sh               build, sign, verify, notarise if possible
#   NOTARY_PROFILE=name scripts/release.sh
# One-time setup of the profile (asks for an app-specific password; nothing is stored in this repo):
#   xcrun notarytool store-credentials kosarakshaka-notary --apple-id <you@example.com> --team-id 8MPY5FTFAK
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Notary credentials belong to the developer team (8MPY5FTFAK), not to one app, so
# the profile the owner's other app (xedni) uses works here too.
if [ -z "${NOTARY_PROFILE:-}" ]; then
  NOTARY_PROFILE=kosarakshaka-notary
  for candidate in kosarakshaka-notary xedni-notary; do
    if xcrun notarytool history --keychain-profile "$candidate" >/dev/null 2>&1; then NOTARY_PROFILE=$candidate; break; fi
  done
fi
OUT=.build/release
# Finished, notarised downloads go to dist/: visible in Finder, ignored by
# git, and kept by `make clean` (which removes only .build/).
DIST=dist
APP="$OUT/Kosarakshaka.app"

scripts/license-gate.sh
scripts/notices.sh
xcodegen generate --quiet
rm -rf "$OUT" && mkdir -p "$OUT"
xcodebuild -project Kosarakshaka.xcodeproj -scheme Kosarakshaka -configuration Release -destination 'generic/platform=macOS' \
  -archivePath "$OUT/Kosarakshaka.xcarchive" archive -quiet
cp -R "$OUT/Kosarakshaka.xcarchive/Products/Applications/Kosarakshaka.app" "$APP"
# The version comes from the app just built, never from Config/App-Info.plist
# before xcodegen has regenerated it: that read the previous version and once
# labelled a 0.1.3 zip as 0.1.2.
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")

# Never ship the test hooks (T-088): a Profile build would let anyone point the
# app at another home folder. COUPLED with project.yml's Profile configuration.
scripts/check-no-test-hooks.sh "$APP"

echo "== Verifying signatures (app, framework, helper)"
codesign --verify --deep --strict --verbose=2 "$APP"
for item in "$APP" "$APP/Contents/Frameworks/KosaCore.framework" "$APP/Contents/Library/LoginItems/Kosarakshaka Monitor.app" "$APP/Contents/Helpers/kosa"; do
  codesign -dvv "$item" 2>&1 | grep -E "^(Authority=Developer ID Application|TeamIdentifier|Timestamp|Runtime Version|flags)" | sed "s|^|  $(basename "$item"): |"
done

# The upload copy stays in .build/; only the stapled zip is published to dist/.
ZIP="$OUT/Kosarakshaka-$VERSION.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "== Notarising with profile $NOTARY_PROFILE"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  mkdir -p "$DIST"
  ZIP="$DIST/Kosarakshaka-$VERSION.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  spctl --assess --type execute --verbose=2 "$APP"
  echo "Ready to distribute: $ZIP"
  scripts/dmg.sh
else
  echo "Signed with Developer ID but NOT notarised: no notarytool profile named \"$NOTARY_PROFILE\"."
  echo "Create it once with:"
  echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <your Apple ID> --team-id 8MPY5FTFAK"
  echo "then run: make release"
fi
