#!/usr/bin/env python3
"""rollcalls.py REC.wav.json SPEAKERS(comma list of names from speakers.conf)
Prints --rollcall NAME:T0:T1 arguments for every solo stretch (>= 12 s) found from the AirPlay mute
commands in the engine log. A stretch with every AirPlay speaker muted is the Bluetooth speaker's solo."""
import sys, json, os, re, datetime as dt
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soakconf
SP = soakconf.speakers()
m = json.load(open(sys.argv[1])); t0 = m["first_sample_wallclock"]; dur = m["frames"] / m["sr"]
want = sys.argv[2].split(","); NAMES = {s["app"]: s["name"] for s in SP if s["kind"] == "airplay"}
BT = next((s["name"] for s in SP if s["kind"] == "bluetooth"), None)
air = [n for n in want if n != BT]
def ep(s): return dt.datetime.strptime(s[:23] + "+0000", "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
ev = []
for line in open(os.path.expanduser("~/Library/Logs/Audiout/engine-debug.log"), errors="replace"):
    if "Sending volume" not in line or line[4:5] != "-": continue
    mm = re.search(r"Sending volume (-?[0-9.]+) to '(.+)'$", line)
    if not mm or mm.group(2) not in NAMES: continue
    try: t = ep(line[:24]) - t0
    except Exception: continue
    if 0 <= t <= dur: ev.append((t, NAMES[mm.group(2)], float(mm.group(1)) <= -30))
muted = {n: False for n in air}; prev = 0.0; out = []
for t, n, mu in ev + [(dur, None, None)]:
    live = [k for k in air if not muted[k]]
    if t - prev >= 12 and prev > 5:
        if len(live) == 1 and len(air) > 1: out.append((live[0], prev + 2.5, t - 1.5))
        elif len(live) == 0 and BT in want: out.append((BT, prev + 2.5, t - 1.5))
    if n in muted: muted[n] = mu
    prev = t
print(" ".join(f"--rollcall {n}:{a:.1f}:{b:.1f}" for n, a, b in out))
