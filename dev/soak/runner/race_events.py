#!/usr/bin/env python3
"""race_events.py SINCE_EPOCH [UNTIL_EPOCH] [NAME] : condensed engine-log timeline for one speaker entry
(default 'Race Test') plus the stand-in announce/withdraw times from runs/standin.log and the app's own
connect/stop events, all as seconds after SINCE. Used to judge each trial of a stand-in speaker test."""
import sys, os, re, json, datetime as dt
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soakconf
t0 = float(sys.argv[1]); t1 = float(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] != "-" else 1e18
name = sys.argv[3] if len(sys.argv) > 3 else "Race Test"
def ep(s): return dt.datetime.strptime(s[:23] + "+0000", "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
KEYS = [("Adding AirPlay device", "listing seen"), ("port -1", "listing gone"), ("Holding", "HOLD AirPlay 2 listing"),
        ("TEARDOWN", "TEARDOWN sent"), ("Switching", "SWITCH to AirPlay 2"), ("Start sync", "START"),
        ("closed RTSP", "speaker closed connection"), ("failed", "FAILED"), ("No response", "no response"),
        ("Sending volume", "volume"), ("device_start: Sending OPTIONS", "AirPlay 1 start begins"), ("GET /info", "AirPlay 2 start begins")]
ev = []
for l in open(os.path.expanduser("~/Library/Logs/Audiout/engine-debug.log"), errors="replace"):
    if l[4:5] != "-" or f"'{name}'" not in l: continue
    try: t = ep(l[:24])
    except Exception: continue
    if not (t0 <= t <= t1): continue
    proto = "AP1" if "[raop]" in l else "AP2"
    for k, tag in KEYS:
        if k in l:
            extra = ""
            if tag == "START": extra = " timing=PTP" if "timing=PTP" in l else " (no PTP)"
            if tag == "volume": extra = " " + re.search(r"volume (-?[0-9.]+)", l).group(1)
            ev.append((t, f"{proto} {tag}{extra}")); break
STANDIN_LOG = os.path.join(soakconf.get("SOAK_DATA"), "runs", "standin.log")
if os.path.exists(STANDIN_LOG):
    for l in open(STANDIN_LOG):
        p = l.split()
        if len(p) >= 4 and t0 <= float(p[0]) <= t1: ev.append((float(p[0]), "STANDIN " + " ".join(p[2:])))
for l in open(os.path.expanduser("~/Library/Logs/Audiout/telemetry.jsonl"), errors="replace"):
    if '"airplay"' not in l: continue
    try: j = json.loads(l)
    except Exception: continue
    if j.get("evt") in ("set_output_set", "connect_requested", "session_failed", "handoff_release", "handoff_resume"):
        t = ep(j["ts"])
        if t0 <= t <= t1: ev.append((t, "APP " + j["evt"] + " " + str({a: b for a, b in j.items() if a in ("added", "removed", "cause", "trigger")})))
for t, s in sorted(ev): print(f"{t - t0:8.2f}  {s}")
