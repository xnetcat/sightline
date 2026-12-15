#!/bin/bash
# CI helper: summarises a `make test` log in the job summary and makes tests that did not run impossible to miss.
# The engine replay tests need BenchData/MPIIFaceGaze/p01 (fetched in CI, not in the repo) and are skipped when it
# is absent. A replay test counts as run only if the log has its "passed" line; anything else is reported.
# Usage: scripts/ci/report-tests.sh <test log>
set -euo pipefail
LOG="${1:?usage: $0 <test log>}"
OUT="${GITHUB_STEP_SUMMARY:-/dev/stdout}"

# Tests that only mean something with the benchmark photos present.
REPLAY_TESTS=(
    "engineCalibratesFromReplayedPhotos:Tests/SightlineEngineTests/ReplayTests.swift"
    "engineReportsHeadphoneDiagnostics:Tests/SightlineEngineTests/ReplayTests.swift"
    "patchCaptureTiming:Tests/SightlineEngineTests/PatchCaptureTests.swift"
    "calibrationKeepsGazePatches:Tests/SightlineEngineTests/PatchCaptureTests.swift"
)

result="$(grep -E 'Test run with [0-9]+ tests? ' "$LOG" | sed 's/^[^T]*//; s/^/- /' || true)"  # one line per test bundle
skipped="$(grep -E 'Test .+ skipped' "$LOG" | sed 's/^[^T]*//' | sort -u || true)"

missing=()
for entry in "${REPLAY_TESTS[@]}"; do
    name="${entry%%:*}"
    grep -Eq "Test ${name}\(.*\) passed" "$LOG" || missing+=("$entry")
done

{
    echo "## Tests"
    echo
    echo "${result:-No Swift Testing result line found in the log.}"
    echo
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "### WARNING: engine replay tests did not run"
        echo
        echo "These tests have no \"passed\" line in the log. They need BenchData/MPIIFaceGaze/p01; if the dataset"
        echo "fetch failed they were skipped and checked nothing:"
        echo
        for entry in "${missing[@]}"; do echo "- \`${entry%%:*}\` (${entry#*:})"; done
    else
        echo "All ${#REPLAY_TESTS[@]} engine replay tests ran against BenchData/MPIIFaceGaze/p01 and passed."
    fi
    if [ -n "$skipped" ]; then
        echo
        echo "### Skipped tests"
        echo
        while IFS= read -r line; do echo "- $line"; done <<< "$skipped"
    fi
} >> "$OUT"

for entry in ${missing[@]+"${missing[@]}"}; do
    echo "::warning title=Replay test did not run::${entry%%:*} (${entry#*:}) has no passing result; BenchData/MPIIFaceGaze/p01 missing?"
done
