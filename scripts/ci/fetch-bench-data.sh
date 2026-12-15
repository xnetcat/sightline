#!/bin/bash
# CI helper: makes BenchData/MPIIFaceGaze available for the engine replay tests (Tests/SightlineEngineTests).
# tools/bench/fetch_mpiifacegaze.py pulls a fixed 200-image subset of each of the 15 MPIIFaceGaze participants
# (about 110 MB) out of the remote zip with HTTP range requests. The dataset is CC BY-NC-SA and is never committed;
# CI keeps it in actions/cache and only fetches what the cache lacks. The fetcher writes absolute image paths into
# samples.jsonl, so it is re-run (it skips images already on disk) whenever those paths do not resolve.
set -euo pipefail
cd "$(dirname "$0")/../.."

P01="BenchData/MPIIFaceGaze/p01"
complete() {
    [ -f "$P01/samples.jsonl" ] || return 1
    local first count
    first="$(head -n 1 "$P01/samples.jsonl" | plutil -extract image raw -o - - 2>/dev/null)" || return 1
    count="$(find "$P01/images" -name '*.jpg' | wc -l | tr -d ' ')"
    [ -f "$first" ] && [ "$count" -ge 200 ]
}

if complete; then
    echo "MPIIFaceGaze subset already present (cache hit)"
    exit 0
fi

VENV="${RUNNER_TEMP:-$(mktemp -d)}/bench-venv"
python3 -m venv "$VENV"
"$VENV/bin/python" -m pip install --disable-pip-version-check --quiet \
    numpy==2.5.5 scipy==1.18.1 pillow==13.0.0 remotezip==0.12.6
"$VENV/bin/python" -I tools/bench/fetch_mpiifacegaze.py
complete || { echo "error: the MPIIFaceGaze subset is still incomplete after fetching" >&2; exit 1; }
du -sh BenchData/MPIIFaceGaze
