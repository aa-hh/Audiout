#!/usr/bin/env python3
"""lvlq.py REC.wav T0 T1 [STEP] : plain RMS level in dBFS between recording seconds T0 and T1 (works on a
file still being written); with STEP, one value per STEP seconds."""
import sys, os, struct, math
p, a, b = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]); step = float(sys.argv[4]) if len(sys.argv) > 4 else None; sr = 44100
def lvl(x, y):
    f = open(p, "rb"); f.seek(4096 + int(x * sr) * 4); d = f.read(int((y - x) * sr) * 4); n = len(d) // 4
    if n == 0: return float("nan")
    v = struct.unpack("<%df" % n, d[:n * 4]); return 20 * math.log10(math.sqrt(sum(q * q for q in v) / n) + 1e-12)
if step is None: print("%.1f" % lvl(a, b))
else:
    t = a; out = []
    while t + step <= b + 1e-9: out.append("%g:%.0f" % (t, lvl(t, t + step))); t += step
    print("  ".join(out))
