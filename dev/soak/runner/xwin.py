# /// script
# dependencies = ["numpy"]
# ///
"""xwin.py REC.wav SRC.wav OFFSET T0 T1 [WIN_MS HOP_MS] : is each speaker present, moment by moment?
For each short window, the strength of the source's copy at each configured speaker's arrival time
(arrival_ms in speakers.conf after OFFSET, searched +-2.5 ms for AirPlay, +-8 ms for Bluetooth), in dB
relative to that speaker's median over T0..T1, plus the raw level. A speaker that stops shows a deep negative number; room noise leaves it near 0."""
import sys, os, numpy as np, wave
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soakconf
rec, src, off, t0, t1 = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
win = float(sys.argv[6]) / 1000 if len(sys.argv) > 6 else 0.2; hop = float(sys.argv[7]) / 1000 if len(sys.argv) > 7 else 0.1
sr = 44100; SP = {s["name"]: (float(s["arrival_ms"]) - h, float(s["arrival_ms"]) + h)
                  for s in soakconf.speakers() if s["arrival_ms"] for h in [8.0 if s["kind"] == "bluetooth" else 2.5]}
if not SP:
    print("xwin.py: no speaker in speakers.conf has arrival_ms: run soak.sh placement measure first", file=sys.stderr)
    sys.exit(2)
w = wave.open(src); fs = w.getframerate(); ch = w.getnchannels()
a = t0 - off - 0.4; w.setpos(int(a * fs)); d = np.frombuffer(w.readframes(int((t1 - t0 + 0.8) * fs)), dtype="<i2").reshape(-1, ch).mean(1) / 32768
s = np.interp(np.arange(int((t1 - t0 + 0.8) * sr)) / sr * fs, np.arange(len(d)), d)          # source at 44.1 kHz, starts at source time a
f = open(rec, "rb"); f.seek(4096 + int(t0 * sr) * 4); r = np.frombuffer(f.read(int((t1 - t0) * sr) * 4), dtype="<f4").astype(float)
s = np.diff(s, prepend=0); rd = np.diff(r, prepend=0)                                            # whiten the pink noise a little
rows = []; n = int(win * sr)
for i in range(0, len(r) - n, int(hop * sr)):
    seg = rd[i:i + n]; out = []
    for name, (l0, l1) in SP.items():
        best = 0.0
        for lag in range(int(l0 * sr / 1000), int(l1 * sr / 1000) + 1):
            j = i - lag + int(0.4 * sr)                # rec sample i (time t0+i/sr) holds source time t0+i/sr-off-lag
            ss = s[j:j + n]
            if j < 0 or len(ss) < n: continue
            g = abs(np.dot(seg, ss)) / (np.dot(ss, ss) + 1e-12)
            if g > best: best = g
        out.append(best)
    rows.append((t0 + i / sr, 20 * np.log10(np.sqrt((r[i:i + n] ** 2).mean()) + 1e-12), out))
med = np.median(np.array([o for _, _, o in rows]), axis=0)
print("   time   level  " + "  ".join("%6s" % k for k in SP))
for t, lv, o in rows:
    print("%8.2f %6.1f  " % (t, lv) + "  ".join("%+6.1f" % (20 * np.log10(x / m + 1e-9)) for x, m in zip(o, med)))
