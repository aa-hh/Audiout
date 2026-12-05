#!/bin/bash
# race_stop_arm.sh W : (stand-in ticked on AirPlay 1 for >= 8 s) announce its AirPlay 2 entry, then wait W
# seconds and return, so the untick click that follows lands about W s after the announcement.
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; python3 -c "import time;open('runs/race_stop.t','w').write(str(time.time()-25))"
bash "$SOAK_ROOT/runner/standin.sh" ap2 start "${SOAK_STANDIN_DEFAULT:-}" >/dev/null 2>&1; python3 -c "import time,sys;time.sleep(float(sys.argv[1]))" "$1"
