#!/bin/bash
# race_move.sh REC : after the stand-in was ticked on AirPlay 1: wait 12 s, announce its AirPlay 2 entry,
# wait 14 s, then print the trial's timeline and the room level before and after.
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; rec="$1"; R0=$(cat runs/$rec.r0); S=$(python3 -c "import time;print(time.time()-14)")
sleep 12; A=$(python3 -c "import time;print(time.time())"); bash "$SOAK_ROOT/runner/standin.sh" ap2 start "${2:-${SOAK_STANDIN_DEFAULT:-}}" >/dev/null 2>&1; sleep 14
python3 "$SOAK_ROOT/runner/race_events.py" $S | sed 's/^/   /'
python3 - "$rec" "$R0" "$A" <<'PY'
import sys,subprocess,os
rec,R0,A=sys.argv[1],float(sys.argv[2]),float(sys.argv[3]); a=A-R0
def l(x,y): return subprocess.run(["python3",os.path.join(os.environ["SOAK_ROOT"],"runner/lvlq.py"),f"runs/{rec}.wav",str(x),str(y)],capture_output=True,text=True).stdout.strip()
print(f"   level: on AirPlay 1 (8 s before the AirPlay 2 entry) {l(a-9,a-1)} dBFS; 4..12 s after it {l(a+4,a+12)} dBFS")
PY
