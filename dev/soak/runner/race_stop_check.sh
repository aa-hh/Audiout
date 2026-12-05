#!/bin/bash
# race_stop_check.sh REC LABEL : 12 s after the untick: timeline of the trial, whether anything started after
# the app's stop, and the room level over the last 6 s. Then prepares the next trial (AirPlay 1 entry only).
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; rec="$1"; sleep 12; S=$(cat runs/race_stop.t); R0=$(cat runs/$rec.r0)
echo "== $2"; python3 "$SOAK_ROOT/runner/race_events.py" $S | grep -vE "STANDIN ap1|AP1 listing seen|connect_requested|volume" | sed 's/^/   /'
python3 - "$S" "$rec" "$R0" <<'PY'
import sys,subprocess,time,re,os
S,rec,R0=float(sys.argv[1]),sys.argv[2],float(sys.argv[3])
out=subprocess.run(["python3",os.path.join(os.environ["SOAK_ROOT"],"runner/race_events.py"),str(S)],capture_output=True,text=True).stdout.splitlines()
ev=[(float(l.split()[0])," ".join(l.split()[1:])) for l in out if l.strip()]
stop=[t for t,s in ev if "set_output_set" in s and "removed': '[Race Test]'" in s]
seen=[t for t,s in ev if s.startswith("AP2 listing seen")]
if stop:
    st=stop[-1]; after=[(t,s) for t,s in ev if t>st+0.001 and ("START" in s or "start begins" in s)]
    print(f"   AirPlay 2 entry seen {seen[-1]-st:+.2f} s relative to the app's stop" if seen else "   AirPlay 2 entry not seen")
    print("   starts after the stop:", after if after else "none")
now=time.time()-R0
l=subprocess.run(["python3",os.path.join(os.environ["SOAK_ROOT"],"runner/lvlq.py"),f"runs/{rec}.wav",str(now-7),str(now-1)],capture_output=True,text=True).stdout.strip()
print(f"   room level 1..7 s ago: {l} dBFS  ({'SILENT' if float(l)<-60 else 'SOUNDING'})")
PY
bash "$SOAK_ROOT/runner/race_prep.sh" ap1 "${SOAK_STANDIN_DEFAULT:-}" >/dev/null 2>&1; echo "   next trial prepared (AirPlay 1 entry only)"
