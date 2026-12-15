#!/bin/bash
# Notarizes and staples a Developer ID signed Sightline.app or DMG, then checks it with Gatekeeper (spctl).
#   scripts/notarize.sh dist/Sightline.app      zips the app, submits it, staples the app
#   scripts/notarize.sh [dist/Sightline-*.dmg]  submits the DMG, staples it, refreshes its .sha256
# A release notarizes the app first, then packages, signs, notarizes and staples the DMG, so the app inside
# the image carries its own ticket (make release does this).
#
# Credentials, in order of preference (docs/RELEASING.md):
#   1. notarytool keychain profile NOTARY_PROFILE (default sightline-notary; if NOTARY_PROFILE is set it must work)
#   2. App Store Connect API key: NOTARY_KEY_ID + (NOTARY_KEY_PATH or NOTARY_KEY_P8_BASE64) [+ NOTARY_ISSUER_ID
#      for team keys]
#   3. Apple ID: NOTARY_APPLE_ID + NOTARY_PASSWORD (app-specific password) + NOTARY_TEAM_ID
# With none of these the script fails before uploading anything. Secret values are never printed.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/common.sh

VERSION="$(sightline_version)"
TARGET="${1:-dist/Sightline-$VERSION-arm64.dmg}"
TARGET="${TARGET%/}"
case "$TARGET" in
    *.app) KIND=app ;;
    *.dmg) KIND=dmg ;;
    *) die "usage: $0 [path/to/Sightline.app | path/to/Sightline-<version>-arm64.dmg]" ;;
esac
[ -e "$TARGET" ] || die "$TARGET not found"

TMP="$(mktemp -d)"
MOUNT=""
cleanup() { [ -n "$MOUNT" ] && hdiutil detach -quiet "$MOUNT" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

# spctl names the signing certificate (a person's name for an individual account); keep it out of logs.
redact() { sed -E 's/^(origin=).*/\1<Developer ID Application certificate, redacted>/'; }

# --- credentials -------------------------------------------------------------------------------------------------
CRED=()
PROFILE="${NOTARY_PROFILE:-sightline-notary}"
if PROBE="$(xcrun notarytool history --keychain-profile "$PROFILE" 2>&1 >/dev/null)"; then
    CRED=(--keychain-profile "$PROFILE")
    echo "Notary credentials: keychain profile '$PROFILE'"
elif [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "$PROBE" | tail -n 3 >&2
    die "notarytool keychain profile '$PROFILE' (NOTARY_PROFILE) is not usable. Create it with:
    xcrun notarytool store-credentials $PROFILE --key <AuthKey.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>"
elif [ -n "${NOTARY_KEY_ID:-}${NOTARY_KEY_PATH:-}${NOTARY_KEY_P8_BASE64:-}" ]; then
    [ -n "${NOTARY_KEY_ID:-}" ] || die "NOTARY_KEY_ID is required with an API key"
    KEY="${NOTARY_KEY_PATH:-}"
    if [ -z "$KEY" ]; then
        [ -n "${NOTARY_KEY_P8_BASE64:-}" ] || die "set NOTARY_KEY_PATH or NOTARY_KEY_P8_BASE64"
        KEY="$TMP/AuthKey.p8"
        (umask 077; printf '%s' "$NOTARY_KEY_P8_BASE64" | base64 --decode > "$KEY") || die "NOTARY_KEY_P8_BASE64 is not valid base64"
    fi
    [ -s "$KEY" ] || die "API key file is missing or empty"
    CRED=(--key "$KEY" --key-id "$NOTARY_KEY_ID")
    [ -n "${NOTARY_ISSUER_ID:-}" ] && CRED+=(--issuer "$NOTARY_ISSUER_ID")
    echo "Notary credentials: App Store Connect API key"
elif [ -n "${NOTARY_APPLE_ID:-}${NOTARY_PASSWORD:-}${NOTARY_TEAM_ID:-}" ]; then
    [ -n "${NOTARY_APPLE_ID:-}" ] && [ -n "${NOTARY_PASSWORD:-}" ] && [ -n "${NOTARY_TEAM_ID:-}" ] \
        || die "Apple ID notarization needs all of NOTARY_APPLE_ID, NOTARY_PASSWORD and NOTARY_TEAM_ID"
    CRED=(--apple-id "$NOTARY_APPLE_ID" --password "$NOTARY_PASSWORD" --team-id "$NOTARY_TEAM_ID")
    echo "Notary credentials: Apple ID"
else
    die "no notarization credentials. Nothing was submitted. Provide one of:
  - a notarytool keychain profile: xcrun notarytool store-credentials sightline-notary ... (or set NOTARY_PROFILE)
  - an App Store Connect API key: NOTARY_KEY_ID, NOTARY_KEY_PATH or NOTARY_KEY_P8_BASE64, NOTARY_ISSUER_ID
  - an Apple ID: NOTARY_APPLE_ID, NOTARY_PASSWORD (app-specific), NOTARY_TEAM_ID
See docs/RELEASING.md. (Keychain profile '$PROFILE' check: $(echo "$PROBE" | head -n 1))"
fi

# --- preflight: only Developer ID + hardened runtime + timestamp can be notarized --------------------------------
APP_TO_CHECK="$TARGET"
if [ "$KIND" = dmg ]; then
    codesign --verify --strict "$TARGET" || die "$TARGET is not signed; build it with SIGHTLINE_SIGN_IDENTITY set"
    MOUNT="$(mktemp -d "$TMP/mnt.XXXX")"
    hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MOUNT" "$TARGET"
    APP_TO_CHECK="$MOUNT/Sightline.app"
fi
INFO="$(codesign -dv --verbose=2 "$APP_TO_CHECK" 2>&1)" || die "cannot read the signature of $APP_TO_CHECK"
grep -q '^Authority=Developer ID Application' <<< "$INFO" || die "the app is not Developer ID signed (ad hoc builds cannot be notarized)"
grep -q 'flags=.*runtime' <<< "$INFO" || die "the app is not signed with the hardened runtime"
grep -q '^Timestamp=' <<< "$INFO" || die "the app signature has no secure timestamp"
codesign --verify --strict --deep "$APP_TO_CHECK" || die "the app signature does not verify"
if [ "$KIND" = dmg ]; then
    if xcrun stapler validate -q "$APP_TO_CHECK" >/dev/null 2>&1; then
        echo "The app inside the DMG is stapled."
    else
        echo "warning: the app inside the DMG is not stapled; offline first launch after copying it out will fail." >&2
        echo "         Notarize dist/Sightline.app before packaging (make release does)." >&2
    fi
    hdiutil detach -quiet "$MOUNT"; MOUNT=""
fi

# --- submit -------------------------------------------------------------------------------------------------------
SUBMIT="$TARGET"
if [ "$KIND" = app ]; then
    SUBMIT="$TMP/Sightline.zip"
    ditto -c -k --sequesterRsrc --keepParent "$TARGET" "$SUBMIT"
fi
echo "Submitting $(basename "$SUBMIT") to the Apple notary service (this usually takes a few minutes)…"
set +e
xcrun notarytool submit "$SUBMIT" "${CRED[@]}" --wait --timeout 1h --output-format json > "$TMP/submit.json"
RC=$?
set -e
ID="$(plutil -extract id raw -o - "$TMP/submit.json" 2>/dev/null || true)"
STATUS="$(plutil -extract status raw -o - "$TMP/submit.json" 2>/dev/null || true)"
echo "Submission ${ID:-<none>}: ${STATUS:-<no status>} (notarytool exit $RC)"
if [ "$STATUS" != "Accepted" ]; then
    cat "$TMP/submit.json" >&2 || true
    if [ -n "$ID" ]; then
        echo "--- notary log for $ID ---" >&2
        xcrun notarytool log "$ID" "${CRED[@]}" >&2 || true
    fi
    die "notarization of $TARGET failed (status: ${STATUS:-unknown})"
fi

# --- staple and check with Gatekeeper ----------------------------------------------------------------------------
xcrun stapler staple "$TARGET"
xcrun stapler validate "$TARGET"
if [ "$KIND" = app ]; then
    # pipefail: the pipeline fails when spctl does.
    spctl -a -vv "$TARGET" 2>&1 | redact || die "Gatekeeper rejected $TARGET"
else
    spctl -a -vv -t open --context context:primary-signature "$TARGET" 2>&1 | redact \
        || die "Gatekeeper rejected $TARGET"
    # Stapling rewrote the DMG, so the checksum has to be recomputed.
    (cd "$(dirname "$TARGET")" && shasum -a 256 "$(basename "$TARGET")" > "$(basename "$TARGET").sha256")
    echo "Updated $TARGET.sha256"
fi
echo "Notarized and stapled $TARGET"
