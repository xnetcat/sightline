#!/bin/bash
# Runs the vision pipeline over the MPIIFaceGaze subset and reports accuracy before and after a
# simulated personal calibration. Fetch the data first: tools/bench/fetch_mpiifacegaze.py
set -euo pipefail
cd "$(dirname "$0")/.."

DATA="BenchData/MPIIFaceGaze"
[ -d "$DATA/p00" ] || { echo "Benchmark data missing: run tools/bench/fetch_mpiifacegaze.py"; exit 1; }

swift build -c release --product sightline-observe
swift build -c release --product sightline-bench
BIN="$(swift build -c release --show-bin-path)"

"$BIN/sightline-bench" lists "$DATA" BenchData/lists
mkdir -p BenchData/obs
for i in $(seq -f "%02g" 0 14); do
    "$BIN/sightline-observe" batch "BenchData/lists/p$i.list.jsonl" --out "BenchData/obs/p$i.jsonl" --no-landmarks --workers 6 | tail -1
done
"$BIN/sightline-bench" mpii "$DATA" BenchData/obs "$@"
