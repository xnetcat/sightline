#!/bin/bash
# Publishes the locally built, notarized DMG as the GitHub release for the current VERSION.
# Run `make release` first. The release is created at the commit you built from, which must already be on
# origin/main, so the published image always corresponds to public source.
#
#   NOTES_FILE=<path>   extra release notes (Markdown) placed above the generated install text
#   DRAFT=1             create the release as a draft
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/lib/common.sh
source scripts/lib/common.sh

version="$(sightline_version)"
tag="v$version"
dmg="dist/Sightline-$version-arm64.dmg"
sum="$dmg.sha256"

command -v gh >/dev/null || die "the GitHub CLI (gh) is required"
[ -f "$dmg" ] && [ -f "$sum" ] || die "$dmg or its .sha256 is missing: run 'make release' first"

# The source being released must be exactly what is public.
[ -z "$(git status --porcelain)" ] || die "the working tree has uncommitted changes; commit them and rebuild"
git fetch --quiet origin main
head="$(git rev-parse HEAD)"
[ "$head" = "$(git rev-parse origin/main)" ] || die "HEAD is not origin/main; push first and rebuild from that commit"

# The image must be newer than the commit it claims to be built from.
commit_time="$(git log -1 --format=%ct)"
dmg_time="$(stat -f %m "$dmg")"
[ "$dmg_time" -ge "$commit_time" ] || die "$dmg is older than the current commit; run 'make release' again"

(cd dist && shasum -a 256 -c "$(basename "$sum")" >/dev/null) || die "checksum file does not match the DMG"
# Hide the certificate holder's name that spctl prints.
assessment="$(spctl -a -vv -t open --context context:primary-signature "$dmg" 2>&1 || true)"
case "$assessment" in
    *"source=Notarized Developer ID"*) ;;
    *) die "$dmg is not a notarized Developer ID image; run 'make release'" ;;
esac
xcrun stapler validate "$dmg" >/dev/null || die "$dmg has no stapled notarization ticket"

if gh release view "$tag" >/dev/null 2>&1; then
    die "a release for $tag already exists; bump VERSION for a new release"
fi

notes="$(mktemp)"
trap 'rm -f "$notes"' EXIT
{
    if [ -n "${NOTES_FILE:-}" ]; then cat "$NOTES_FILE"; echo; fi
    echo "Developer ID signed and notarized by Apple. Requires macOS 14 or later on an Apple silicon MacBook."
    echo
    echo "Open \`$(basename "$dmg")\` and drag Sightline to Applications."
    echo
    echo "SHA-256: \`$(cut -d' ' -f1 "$sum")\`"
    echo
    echo "The bundled gaze network is licensed for non-commercial use only; see NOTICE.md."
} > "$notes"

args=("$tag" "$dmg" "$sum" --target "$head" --title "Sightline $version" --notes-file "$notes")
[ "${DRAFT:-0}" = 1 ] && args+=(--draft)
gh release create "${args[@]}"
echo "Published $tag from $head"
