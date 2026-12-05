#!/bin/bash
# local_one.sh RUN TAG analyze-args... : one analysis on THIS Mac (only when no speaker test is running).
export VECLIB_MAXIMUM_THREADS=2 OMP_NUM_THREADS=2 OPENBLAS_NUM_THREADS=2
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; run="$1"; shift; tag="$1"; shift; out="$run-$tag"; mkdir -p "results/$out" tmp-local
echo "args: $*" > "results/$out/verdict.txt"
SOAK_TMP="$PWD/tmp-local" TMPDIR="$PWD/tmp-local" nice -n 5 uv run -q "$SOAK_ROOT/tools/analyze.py" "runs/$run.wav" --source "$SOAK_SOURCE" "$@" --json "results/$out/group.json" >> "results/$out/verdict.txt" 2>&1
echo "analyze rc=$?" >> "results/$out/verdict.txt"
