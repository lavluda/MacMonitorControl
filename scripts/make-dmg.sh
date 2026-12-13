#!/bin/bash
# Build a Developer ID signed, notarized, styled DMG in dist/.
# Needs APPLE_SIGNING_IDENTITY, APPLE_TEAM_ID; plus APPLE_ID and APPLE_PASSWORD to notarize.
# Tools: rsvg-convert (brew librsvg) and uvx (brew uv, fetches dmgbuild).
# Usage: source ~/path/to/apple.env && scripts/make-dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."
: "${APPLE_SIGNING_IDENTITY:?set APPLE_SIGNING_IDENTITY}" "${APPLE_TEAM_ID:?set APPLE_TEAM_ID}"

NAME="Mac Monitor Control"
VERSION=$(grep -m1 'MARKETING_VERSION' MacMonitorControl.xcodeproj/project.pbxproj | sed -E 's/.*= ([^;]+);/\1/')
OUT="dist/MacMonitorControl-$VERSION.dmg"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mmc-dmg.XXXXXX")   # internal disk: exFAT AppleDouble files break signing
trap 'rm -rf "$WORK"' EXIT

xcodebuild -scheme MacMonitorControl -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$WORK/dd" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$APPLE_SIGNING_IDENTITY" \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  OTHER_CODE_SIGN_FLAGS="--timestamp" clean build -quiet
APP="$WORK/dd/Build/Products/Release/MacMonitorControl.app"
codesign --verify --deep --strict "$APP"

# dmgbuild writes the Finder layout directly, so it does not depend on how the user's Finder windows behave.
rsvg-convert -w 660 -h 400 Design/DMGBackground.svg -o "$WORK/bg.png"
rsvg-convert -w 1320 -h 800 Design/DMGBackground.svg -o "$WORK/bg@2x.png"
mkdir -p dist; rm -f "$OUT"
uvx dmgbuild -s Design/dmg-settings.py -D app="$APP" -D background="$WORK/bg.png" "$NAME" "$OUT"
codesign --sign "$APPLE_SIGNING_IDENTITY" --timestamp "$OUT"

if [[ -n "${APPLE_ID:-}" && -n "${APPLE_PASSWORD:-}" ]]; then
  xcrun notarytool submit "$OUT" --apple-id "$APPLE_ID" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID" --wait
  xcrun stapler staple "$OUT"
  spctl -a -t open --context context:primary-signature -vv "$OUT"
else
  echo "APPLE_ID/APPLE_PASSWORD not set: DMG signed but not notarized." >&2
fi
echo "$OUT"
