#!/bin/sh
# Packages the notarised, stapled app from scripts/release.sh into a
# drag-to-Applications disk image, signs the image with Developer ID,
# notarises it and staples the ticket to it. Only macOS's own tools are used
# (hdiutil, codesign, notarytool, stapler).
#   scripts/dmg.sh                   packages .build/release/Kosarakshaka.app into dist/
#   NOTARY_PROFILE=name scripts/dmg.sh
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUT=.build/release
DIST=dist
APP="$OUT/Kosarakshaka.app"

if [ -z "${NOTARY_PROFILE:-}" ]; then
  NOTARY_PROFILE=kosarakshaka-notary
  for candidate in kosarakshaka-notary xedni-notary; do
    if xcrun notarytool history --keychain-profile "$candidate" >/dev/null 2>&1; then NOTARY_PROFILE=$candidate; break; fi
  done
fi
if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "No notarytool profile named \"$NOTARY_PROFILE\"; a disk image is only made for a notarised app." >&2
  exit 1
fi
# The image holds the app as release.sh left it, so that app must already
# carry its own stapled ticket: it then opens offline once copied out.
if ! xcrun stapler validate -q "$APP" 2>/dev/null; then
  echo "$APP is not notarised and stapled; run scripts/release.sh first." >&2
  exit 1
fi
IDENTITY=$(security find-identity -v -p codesigning | awk '/Developer ID Application:/ { print $2; exit }')
if [ -z "$IDENTITY" ]; then
  echo "No Developer ID Application identity in the keychain." >&2
  exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
mkdir -p "$DIST"
DMG="$DIST/Kosarakshaka-$VERSION.dmg"
STAGE="$OUT/dmg-stage"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Kosarakshaka.app"
ln -s /Applications "$STAGE/Applications"

echo "== Building $DMG"
hdiutil create -quiet -volname "Kosarakshaka $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG"
rm -rf "$STAGE"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --strict --verbose=2 "$DMG"

echo "== Notarising $DMG with profile $NOTARY_PROFILE"
RESULT="$OUT/dmg-notarise-result.txt"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$RESULT"
# notarytool exits 0 even when Apple rejects the upload, so read the verdict.
if ! grep -q "status: Accepted" "$RESULT"; then
  SUBMISSION=$(awk '/^  id: / { print $2; exit }' "$RESULT")
  echo "Notarisation was not accepted. Apple's log:" >&2
  xcrun notarytool log "$SUBMISSION" --keychain-profile "$NOTARY_PROFILE" >&2 || true
  exit 1
fi
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "Ready to distribute: $DMG"
