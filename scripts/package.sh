#!/bin/bash
# Packages dist/Sightline.app into dist/Sightline-<version>-arm64.dmg (app + /Applications symlink), signs the DMG
# when SIGHTLINE_SIGN_IDENTITY is set (same rules as build-app.sh) and writes <dmg>.sha256 next to it.
# Build the app first (make app); for a release, notarize and staple the app before packaging (make release).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/common.sh

VERSION="$(sightline_version)"
resolve_sign_identity
APP="dist/Sightline.app"
DMG="dist/Sightline-$VERSION-arm64.dmg"

[ -d "$APP" ] || die "$APP missing; run 'make app' first"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
[ "$APP_VERSION" = "$VERSION" ] || die "$APP is version $APP_VERSION but VERSION is $VERSION; rebuild it"
codesign --verify --strict --deep "$APP" || die "$APP has an invalid signature"
if [ "$SIGN_MODE" = developer-id ]; then
    # A Developer ID DMG around an ad hoc app would only fail later at notarization or Gatekeeper.
    INFO="$(codesign -dv --verbose=2 "$APP" 2>&1)"
    grep -q '^Authority=Developer ID Application' <<< "$INFO" \
        || die "$APP is not Developer ID signed; rebuild it with SIGHTLINE_SIGN_IDENTITY set"
    grep -q 'flags=.*runtime' <<< "$INFO" || die "$APP lacks the hardened runtime"
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Sightline.app"
ln -s /Applications "$STAGE/Applications"
# The licences are also readable without opening the app bundle.
[ -f "$APP/Contents/Resources/Licenses/NOTICE.md" ] || die "$APP has no Licenses folder; rebuild it with scripts/build-app.sh"
ditto "$APP/Contents/Resources/Licenses" "$STAGE/Licenses"

rm -f "$DMG" "$DMG.sha256"
hdiutil create -quiet -volname "Sightline $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"

if [ "$SIGN_MODE" = developer-id ]; then
    codesign --force --timestamp --sign "$SIGN_ID" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} "$DMG"
    codesign --verify --strict --verbose=1 "$DMG"
    echo "Signed $DMG with Developer ID identity SHA-1 $SIGN_ID"
else
    echo "Built unsigned $DMG (ad hoc app inside)"
fi
(cd dist && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Wrote $DMG.sha256"
