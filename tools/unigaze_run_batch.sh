#!/bin/bash
cd "$(dirname "$0")/.."
for i in 00 01 02 03 04 05 06 07 08 09 10 11 12 13 14; do
  date +%T; echo "p$i"
  .build/release/sightline-observe batch BenchData/lists/p$i.list.jsonl --out BenchData/obs-unigaze-b16/p$i.jsonl --no-landmarks --workers 6 --models tools/downloads/unigaze/models-b16 | tail -1
done
echo ALLDONE; date +%T
