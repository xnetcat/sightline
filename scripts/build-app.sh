#!/bin/bash
# Builds dist/Sightline.app: release binary + ONNX Runtime + models.
#
# Signing (see docs/RELEASING.md):
#   default                              ad hoc signature (CI without secrets, contributors); runs on this Mac only
#   SIGHTLINE_SIGN_IDENTITY=auto         first "Developer ID Application" identity in the keychain
#   SIGHTLINE_SIGN_IDENTITY=<SHA-1|name> that identity
# Developer ID builds use the hardened runtime, a secure timestamp and Resources/Sightline.entitlements, and sign
# inside out (bundled dylib first, then the app) without --deep.
#
# Version: CFBundleShortVersionString comes from VERSION; CFBundleVersion from SIGHTLINE_BUILD_NUMBER, else the
# git commit count, else 1.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/common.sh

VERSION="$(sightline_version)"
BUILD_NUMBER="${SIGHTLINE_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || die "build number must be a positive integer, got '$BUILD_NUMBER'"
resolve_sign_identity

ORT_DYLIB="Vendor/onnxruntime/lib/libonnxruntime.1.dylib"
[ -f "$ORT_DYLIB" ] || die "$ORT_DYLIB missing; run 'make deps' first"

swift build -c release --product Sightline
BIN="$(swift build -c release --show-bin-path)/Sightline"
APP="dist/Sightline.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/Models"
cp "$BIN" "$APP/Contents/MacOS/Sightline"
cp "$ORT_DYLIB" "$APP/Contents/Frameworks/libonnxruntime.1.dylib"
cp Models/*.onnx Models/*.json "$APP/Contents/Resources/Models/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Licence texts travel with every copy of the app: our own, the third-party notice, Apache-2.0 (MediaPipe models)
# and ONNX Runtime's licence and third-party notices (MIT requires the notice in all copies).
LICENSES="$APP/Contents/Resources/Licenses"
mkdir -p "$LICENSES"
for f in LICENSE NOTICE.md LICENSES/Apache-2.0.txt Models/SOURCES.md \
         Vendor/onnxruntime/LICENSE Vendor/onnxruntime/ThirdPartyNotices.txt; do
    [ -f "$f" ] || die "licence file $f is missing; it must ship inside the app"
done
cp LICENSE "$LICENSES/LICENSE.txt"
cp NOTICE.md "$LICENSES/NOTICE.md"
cp LICENSES/Apache-2.0.txt "$LICENSES/Apache-2.0.txt"
cp Models/SOURCES.md "$LICENSES/Models-SOURCES.md"
cp Vendor/onnxruntime/LICENSE "$LICENSES/onnxruntime-LICENSE.txt"
cp Vendor/onnxruntime/ThirdPartyNotices.txt "$LICENSES/onnxruntime-ThirdPartyNotices.txt"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"

# Drop the build-tree rpath (Package.swift adds <package dir>/Vendor/onnxruntime/lib for `swift run`/tests) so the
# app only loads the bundled runtime, then make sure no absolute rpath is left.
EXE="$APP/Contents/MacOS/Sightline"
rpaths() { otool -l "$EXE" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }'; }
while read -r rpath; do
    case "$rpath" in /*) install_name_tool -delete_rpath "$rpath" "$EXE" ;; esac
done <<< "$(rpaths)"
LEFT="$(rpaths)"
if grep -q '^/' <<< "$LEFT"; then
    die "an absolute LC_RPATH is still present in $EXE: $LEFT"
fi

if [ "$SIGN_MODE" = adhoc ]; then
    codesign --force --sign - "$APP/Contents/Frameworks/libonnxruntime.1.dylib"
    codesign --force --sign - "$APP"
    echo "Built $APP $VERSION ($BUILD_NUMBER), ad hoc signed: runs on this Mac, cannot be notarized"
else
    echo "Signing with Developer ID identity SHA-1 $SIGN_ID"
    # Inside out: nested code first. --force replaces the vendor's signature on the ONNX Runtime dylib so it
    # carries our Team ID, which library validation under the hardened runtime requires.
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} \
        "$APP/Contents/Frameworks/libonnxruntime.1.dylib"
    codesign --force --options runtime --timestamp --entitlements Resources/Sightline.entitlements \
        --sign "$SIGN_ID" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} "$APP"
    codesign --verify --strict --deep --verbose=1 "$APP"
    echo "Built $APP $VERSION ($BUILD_NUMBER), Developer ID signed with the hardened runtime"
fi
