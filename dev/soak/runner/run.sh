#!/bin/bash
# run.sh NAME SECONDS : record+play runs/NAME for SECONDS, then print the log summary.
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; name="$1"; secs="$2"
"$SOAK_ROOT/runner/play_rec.sh" "runs/$name" "$SOAK_SOURCE" "$secs" || exit; "$SOAK_ROOT/runner/logsum.sh" "$name"
