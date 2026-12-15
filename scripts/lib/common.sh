# Shared helpers for the release scripts. Source it; do not run it.
# shellcheck shell=bash
# shellcheck disable=SC2034  # SIGN_MODE, SIGN_ID and SIGN_KEYCHAIN_ARGS are read by the sourcing script

die() { echo "error: $*" >&2; exit 1; }

# Prints the version from the top-level VERSION file (the single source of truth).
sightline_version() {
    local v
    v="$(tr -d '[:space:]' < VERSION)" || die "VERSION file missing"
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must be MAJOR.MINOR.PATCH, got '$v'"
    echo "$v"
}

# Sets SIGN_MODE (adhoc | developer-id) and SIGN_ID (the identity's SHA-1 hash, or "-" for ad hoc).
#   SIGHTLINE_SIGN_IDENTITY unset, empty or "-"  ad hoc (CI without secrets, contributors)
#   SIGHTLINE_SIGN_IDENTITY=auto                  first valid "Developer ID Application" identity
#   SIGHTLINE_SIGN_IDENTITY=<name or SHA-1>       that identity; it must be a valid code signing identity
#   SIGHTLINE_KEYCHAIN=<path>                     search only this keychain (CI's temporary keychain)
# Only the SHA-1 is ever printed: the identity's name contains a person's name and must stay out of logs.
resolve_sign_identity() {
    local requested="${SIGHTLINE_SIGN_IDENTITY:-}" identities line
    SIGN_KEYCHAIN_ARGS=()
    [ -n "${SIGHTLINE_KEYCHAIN:-}" ] && SIGN_KEYCHAIN_ARGS=(--keychain "$SIGHTLINE_KEYCHAIN")
    if [ -z "$requested" ] || [ "$requested" = "-" ]; then
        SIGN_MODE=adhoc; SIGN_ID="-"; return
    fi
    identities="$(security find-identity -v -p codesigning ${SIGHTLINE_KEYCHAIN:+"$SIGHTLINE_KEYCHAIN"})" \
        || die "could not list code signing identities"
    if [ "$requested" = "auto" ]; then
        line="$(grep -m1 '"Developer ID Application: ' <<< "$identities" || true)"
        [ -n "$line" ] || die "SIGHTLINE_SIGN_IDENTITY=auto but no valid 'Developer ID Application' identity was found"
    else
        line="$(grep -F -m1 -e "\"$requested\"" -e " $requested " <<< "$identities" || true)"
        [ -n "$line" ] || die "SIGHTLINE_SIGN_IDENTITY does not name a valid code signing identity"
        grep -q '"Developer ID Application: ' <<< "$line" \
            || die "SIGHTLINE_SIGN_IDENTITY must be a 'Developer ID Application' identity for distribution"
    fi
    SIGN_ID="$(awk '{print $2}' <<< "$line")"
    [[ "$SIGN_ID" =~ ^[0-9A-F]{40}$ ]] || die "could not read the identity's SHA-1"
    SIGN_MODE=developer-id
}
