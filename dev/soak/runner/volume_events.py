#!/usr/bin/env python3
"""volume_events.py REC.wav.json -> AirPlay volume commands (mute = -30.0) inside the recording,
in seconds after the recording's first sample. Used to place roll-call (solo) stretches exactly."""
import sys, json, os, re, datetime as dt
m = json.load(open(sys.argv[1])); t0 = m["first_sample_wallclock"]; t1 = t0 + m["frames"] / m["sr"]
def ep(s): return dt.datetime.strptime(s[:23] + "+0000", "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
last = {}
for line in open(os.path.expanduser("~/Library/Logs/Audiout/engine-debug.log"), errors="replace"):
    if "Sending volume" not in line or line[4:5] != "-": continue
    try: t = ep(line[:24])
    except Exception: continue
    if not (t0 <= t <= t1): continue
    mm = re.search(r"Sending volume (-?[0-9.]+) to '([^']+)'", line)
    if not mm: continue
    v, name = float(mm.group(1)), mm.group(2)
    if last.get(name) == v: continue
    last[name] = v
    print(f"{t - t0:8.2f}  {name:12s} {'MUTED' if v <= -30 else 'volume %.1f' % v}")
