#!/bin/bash
# race_prep.sh ap1|ap2|both [TARGET] : withdraw the stand-in, wait until the app has seen it go, then
# announce the entries named (ap1 only, ap2 only, or ap2 then ap1) and wait until the app has seen them.
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; tgt="${2:-${SOAK_STANDIN_DEFAULT:-}}"; L=~/Library/Logs/Audiout/engine-debug.log
bash "$SOAK_ROOT/runner/standin.sh" all stop >/dev/null 2>&1
n=0; until [ $n -ge 10 ]; do n=$((n+1)); sleep 1; done
case "$1" in ap1) bash "$SOAK_ROOT/runner/standin.sh" ap1 start $tgt >/dev/null 2>&1 ;; ap2) bash "$SOAK_ROOT/runner/standin.sh" ap2 start $tgt >/dev/null 2>&1 ;;
  both) bash "$SOAK_ROOT/runner/standin.sh" ap2 start $tgt >/dev/null 2>&1; sleep 3; bash "$SOAK_ROOT/runner/standin.sh" ap1 start $tgt >/dev/null 2>&1 ;; esac
sleep 5; grep -E "'Race Test'" $L | grep -E "Adding AirPlay device|port -1" | tail -3 | cut -c1-120
