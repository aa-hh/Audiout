# /// script
# dependencies = ["numpy"]
# ///
"""xlag.py REC.wav SRC.wav OFFSET LAGMIN_MS LAGMAX_MS WIN_S T0 [T1 STEP] : arrival time (ms after OFFSET) of the
strongest copy of the source in each WIN_S window starting at T0, T0+STEP, ... Use on a stretch where one
speaker plays alone, or with a lag range that holds only one speaker."""
import sys, numpy as np, wave
rec, src, off, l0, l1, win = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]), float(sys.argv[6])
t0 = float(sys.argv[7]); t1 = float(sys.argv[8]) if len(sys.argv) > 8 else t0 + win; step = float(sys.argv[9]) if len(sys.argv) > 9 else win
sr = 44100; w = wave.open(src); fs = w.getframerate(); ch = w.getnchannels(); out = []
t = t0
while t + win <= t1 + 1e-6:
    a = t - off - l1 / 1000 - 0.05; w.setpos(int(a * fs)); n_s = int((win + (l1 - l0) / 1000 + 0.1) * fs)
    d = np.frombuffer(w.readframes(n_s), dtype="<i2").reshape(-1, ch).mean(1) / 32768
    s = np.interp(np.arange(int(n_s / fs * sr)) / sr * fs, np.arange(len(d)), d); s = np.diff(s, prepend=0)
    f = open(rec, "rb"); f.seek(4096 + int(t * sr) * 4); r = np.frombuffer(f.read(int(win * sr) * 4), dtype="<f4").astype(float); r = np.diff(r, prepend=0)
    c = np.correlate(s, r, mode="valid")           # c[k]: source start a + k/sr aligned with rec start t
    k = int(np.argmax(np.abs(c))); lag = (t - (a + k / sr) - off) * 1000
    srt = np.sort(np.abs(c)); out.append("%.0f:%+.2f(%.0fx)" % (t, lag, srt[-1] / (np.median(srt) + 1e-12)))
    t += step
print("  ".join(out))
