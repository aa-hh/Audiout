#!/bin/bash
# mule_fetch.sh NAME : copies results/NAME/ back from the second Mac and prints the verdict (or "still running").
set -u; . "$(dirname "$0")/env.sh"; need_mule; cd "$SOAK_DATA" || exit 1; run="$1"; mkdir -p "results/$run"
rsync -a "${SOAK_MULE}:$SOAK_MULE_DIR/results/$run/" "results/$run/" 2>/dev/null \
  || { echo "mule_fetch.sh: could not copy results/$run from the second Mac: it cannot be reached or has no such result"; exit 2; }
if grep -q "^analyze rc=" "results/$run/verdict.txt" 2>/dev/null; then grep -vE "^\s+evidence" "results/$run/verdict.txt" | cut -c1-300 | tail -40; else echo "analysis still running on the second Mac"; fi
