#!/bin/bash
# mule_job.sh DIR RUN TAG analyze-args... : one analysis on the second Mac, run from DIR; results in results/RUN-TAG/.
# Runs the analyze.py that sits beside this script (mule_queue.sh copies both into DIR/tmp/tools-<checksum>/).
# Leaves tmp/jobs/<its process id> while it runs, so mule_queue.sh and soak.sh check can count running jobs.
export PATH=/opt/homebrew/bin:$HOME/.local/bin:$PATH VECLIB_MAXIMUM_THREADS=2 OMP_NUM_THREADS=2 OPENBLAS_NUM_THREADS=2
here=$(cd "$(dirname "$0")" && pwd); cd "$1" || exit 1; shift; mkdir -p tmp/jobs; marker="tmp/jobs/$$"; : > "$marker"; trap 'rm -f "$marker"' EXIT
run="$1"; shift; tag="$1"; shift; out="$run-$tag"; mkdir -p "results/$out"
echo "args: $*" > "results/$out/verdict.txt"
SOAK_TMP="$PWD/tmp" nice -n 5 uv run -q "$here/analyze.py" "runs/$run.wav" --source sources/soak-3700-seed1.wav "$@" --json "results/$out/group.json" >> "results/$out/verdict.txt" 2>&1
echo "analyze rc=$?" >> "results/$out/verdict.txt"
