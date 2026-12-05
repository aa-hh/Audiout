#!/bin/bash
# logsum.sh RUN -> recorder integrity + app-log summary for runs/RUN (between play_start and end)
. "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; run="$1"; cat "runs/$run.rec.log"; A=$(awk '/play_start/{print $2}' "runs/$run.marks"); B=$(awk '/^end/{print $2}' "runs/$run.marks")
python3 "$SOAK_ROOT/runner/runlog.py" $A $B | grep -vE "bt_clock_deviation|capture_health|write_cadence|^window|bt_sink_health" | cut -c1-300
python3 - $A $B <<'PY'
import sys,json,os,datetime as dt
a,b=float(sys.argv[1]),float(sys.argv[2])
def ep(s): return dt.datetime.strptime(s[:23]+"+0000","%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
h=[];bt=[]
for fn in ("telemetry.jsonl.1","telemetry.jsonl"):
    p=os.path.expanduser("~/Library/Logs/Audiout/"+fn)
    if not os.path.exists(p): continue
    for l in open(p,errors="replace"):
        if '"capture_health"' in l or '"bt_sink_health"' in l:
            try: j=json.loads(l)
            except Exception: continue
            if a<=ep(j["ts"])<=b: (h if j["evt"]=="capture_health" else bt).append(j)
s=lambda r,k: sum(int(j.get(k,0)) for j in r); mx=lambda r,k: max([float(j.get(k,0)) for j in r] or [0])
print(f"capture: {b-a:.0f}s lines={len(h)} lockWaits={s(h,'snapshotWaits')} overloads={s(h,'ioOverloads')} stepAnomalies={s(h,'sampleStepAnomalies')} ringOverflows={s(h,'ringOverflows')} ringOversize={s(h,'ringOversize')} ringMaxDepth={mx(h,'ringMaxDepth'):.0f} maxIoBlockMs={mx(h,'maxIoBlockMs')} maxHandleMs={mx(h,'maxHandleMs')}")
if bt: print(f"bluetooth: lines={len(bt)} renderCycles={s(bt,'cycles')} renderLockMisses={s(bt,'renderLockMisses')} renderSilentMisses={s(bt,'renderSilentMisses')} enqueueLockMisses={s(bt,'enqueueLockMisses')}")
PY
# macOS audio overloads during the run (a player or recorder stumbling shows here, with the client that timed out)
S=$(date -r ${A%.*} "+%Y-%m-%d %H:%M:%S"); E=$(date -r $(( ${B%.*} - 3 )) "+%Y-%m-%d %H:%M:%S")
/usr/bin/log show --start "$S" --end "$E" --predicate 'process == "coreaudiod" AND eventMessage CONTAINS "num_continuous_silent_io_cycles"' --style compact 2>/dev/null | python3 -c "
import sys,re
n=0
for l in sys.stdin:
    m=re.search(r'careporting_timestamp\": ([0-9.]+)',l)
    if not m: continue
    n+=1; t=float(m.group(1))-$A
    host=re.search(r'\"HostApplicationDisplayID\": ([^,]+)',l); dur=re.search(r'HAL_client_IO_duration\": (\d+)',l); sil=re.search(r'num_continuous_silent_io_cycles\": (\d+)',l)
    print(f'   system audio overload at +{t:.1f}s after play start: client={host.group(1) if host else \"?\"} clientIoMs={int(dur.group(1))/1e6 if dur else 0:.1f} silentCycles={sil.group(1) if sil else \"?\"}')
print('system audio overloads during run (excluding the last 3 s):',n)"
