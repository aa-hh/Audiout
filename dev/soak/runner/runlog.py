#!/usr/bin/env python3
"""Summarise the app's own evidence for a time window: runlog.py FROM_EPOCH TO_EPOCH
Reads ~/Library/Logs/Audiout/telemetry.jsonl(.1) and engine-debug.log."""
import sys, json, os, re, collections, datetime as dt
t0, t1 = float(sys.argv[1]), float(sys.argv[2])
L = os.path.expanduser("~/Library/Logs/Audiout/")
def ep(s):
    return dt.datetime.strptime(s[:23] + "+0000", "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
QUIET = {"stream_health","send_sched","leveled_health","exclusion_resolved","eq_plan","eq_plan_applied","probe_verdict","reported_vs_actual","bt_sink_health","drift_tracking_state"}
cnt = collections.Counter(); notable = []; drops = collections.defaultdict(int); silent = collections.defaultdict(float); wcd = []
for fn in ("telemetry.jsonl.1", "telemetry.jsonl"):
    p = L + fn
    if not os.path.exists(p): continue
    for line in open(p, errors="replace"):
        if '"ts":"' not in line: continue
        try: j = json.loads(line); t = ep(j["ts"])
        except Exception: continue
        if not (t0 <= t <= t1): continue
        e = j.get("evt"); cnt[e] += 1
        if e == "stream_health":
            d = j.get("devices"); drops[d] = max(drops[d], int(j.get("dropped_writes", 0))); silent[d] = max(silent[d], float(j.get("silent_s", 0)))
        elif e == "write_cadence_drift": wcd.append(j)
        elif j.get("level") == "error" or e not in QUIET:
            notable.append((t - t0, j))
print(f"window {t1-t0:.0f}s  telemetry events: " + ", ".join(f"{k}={v}" for k, v in cnt.most_common()))
print("stream_health max dropped_writes / max silent_s per device:", {k: (drops[k], silent[k]) for k in drops})
if wcd:
    keys = [k for k in wcd[-1] if k not in ("ts","sid","cat","evt","level")]
    print("write_cadence_drift last:", {k: wcd[-1][k] for k in keys})
print("--- notable telemetry (t rel s):")
for t, j in notable:
    lvl = "ERR " if j.get("level") == "error" else ""
    print(f"  {t:8.1f} {lvl}{j.get('cat')}:{j.get('evt')} " + " ".join(f"{k}={v}" for k, v in j.items() if k not in ("ts","sid","cat","evt","level"))[:200])
rt = collections.Counter(); other = collections.Counter(); bad = []
p = L + "engine-debug.log"
if os.path.exists(p):
    for line in open(p, errors="replace"):
        if len(line) < 25 or line[4] != "-": continue
        try: t = ep(line[:24])
        except Exception: continue
        if not (t0 <= t <= t1): continue
        if "retransmit" in line.lower():
            m = re.search(r"'([^']+)'", line); rt[(m.group(1) if m else "?", int((t - t0)//60))] += 1
        elif re.search(r"fail|error|timeout|lost|disconnect|teardown|outside buffer|could not|unexpected|giving up", line, re.I):
            bad.append(f"  {t-t0:8.1f} {line[25:220].rstrip()}")
print("--- engine log: retransmit lines per device per minute:", dict(sorted(rt.items())) or "none")
print(f"--- engine log: {len(bad)} lines matching fail/error/timeout/lost/disconnect/teardown:")
for b in bad[:40]: print(b)
