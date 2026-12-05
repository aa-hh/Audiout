# /// script
# dependencies = ["numpy","soundfile","scipy"]
# ///
"""ppm.py REC SRC T... : lag of the recording against the source (band 300-6000 Hz) in 4 s windows at each
recording time T; prints lag in ms and the drift in ppm between first and last. Template-free."""
import sys, numpy as np, soundfile as sf
from scipy import signal
rec, src = sys.argv[1], sys.argv[2]; ts = [float(t) for t in sys.argv[3:]]
fr = sf.info(rec).samplerate; fs_ = sf.info(src).samplerate; W = 4.0; out = []
for t in ts:
    x, _ = sf.read(rec, start=int(t * fr), stop=int((t + W) * fr), dtype="float32")
    s0 = max(0.0, t - 12.0); y, _ = sf.read(src, start=int(s0 * fs_), stop=int((t + W + 2) * fs_), dtype="float32")
    if y.ndim > 1: y = y[:, 0]
    if fr != fs_: x = signal.resample_poly(x, fs_, fr) if (fs_ % 100 == 0 and fr % 100 == 0) else x
    sos = signal.butter(4, [300, 6000], btype="band", fs=fs_, output="sos"); x = signal.sosfilt(sos, x); y = signal.sosfilt(sos, y)
    c = signal.correlate(y, x, mode="valid"); k = int(np.argmax(np.abs(c)))
    lag = (t - (s0 + k / fs_)) * 1000; out.append((t, lag)); print(f"rec {t:8.1f} s: source position {s0 + k / fs_:9.4f} s, lag {lag:9.2f} ms, peak/median {np.abs(c).max() / np.median(np.abs(c)):.0f}")
if len(out) > 1: print(f"drift {(out[-1][1] - out[0][1]) / (out[-1][0] - out[0][0]) * 1000:+.1f} ppm (positive = recording falls behind the source)")
